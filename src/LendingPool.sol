// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {ERC4626} from "@openzeppelin/contracts/token/ERC20/extensions/ERC4626.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {ICardPriceOracle} from "./interfaces/ICardPriceOracle.sol";
import {ILendingPool} from "./interfaces/ILendingPool.sol";

/// @title LendingPool
/// @notice USDC lending pool where borrowers use Courtyard Pokemon card NFTs as collateral
/// @dev Lenders deposit USDC and receive ERC4626 vault shares. Borrowers lock NFTs to borrow USDC.
contract LendingPool is ILendingPool, ERC4626, ReentrancyGuard, Pausable, Ownable2Step, IERC721Receiver {
    using SafeERC20 for IERC20;
    using Math for uint256;

    // ─── Constants ───────────────────────────────────────────────────

    uint256 public constant BPS = 10_000;
    uint256 public constant PRECISION = 1e18;
    uint256 public constant SECONDS_PER_YEAR = 365 days;

    // ─── Configuration ───────────────────────────────────────────────

    ICardPriceOracle public immutable oracle;
    IERC721 public immutable pokemonNFT;

    uint256 public maxLTV = 5000; // 50%
    uint256 public liquidationThreshold = 6500; // 65%
    uint256 public interestRateBPS = 1200; // 12% APR
    uint256 public interestGracePeriod = 30 days;
    uint256 public maxLoanDuration = 180 days;
    uint256 public minBorrow = 50_000000; // $50 USDC

    address public liquidationEngine;

    // ─── Loan State ──────────────────────────────────────────────────

    uint256 public nextLoanId = 1;
    mapping(uint256 => Loan) internal _loans;
    mapping(uint256 => uint256) public nftToLoan; // nftTokenId → loanId

    uint256 public totalBorrowed;
    uint256 public totalInterestAccrued;

    // ─── Errors ──────────────────────────────────────────────────────

    error ExceedsMaxLTV();
    error BelowMinBorrow();
    error LoanNotActive();
    error NotBorrower();
    error InsufficientLiquidity();
    error LoanExpired();
    error OnlyLiquidationEngine();
    error NFTAlreadyCollateral();

    // ─── Constructor ─────────────────────────────────────────────────

    constructor(
        IERC20 _usdc,
        ICardPriceOracle _oracle,
        IERC721 _pokemonNFT
    )
        ERC4626(_usdc)
        ERC20("PokeLend USDC", "plUSDC")
        Ownable(msg.sender)
    {
        oracle = _oracle;
        pokemonNFT = _pokemonNFT;
    }

    // ─── ERC4626 Overrides (Lender Side) ─────────────────────────────

    function totalAssets() public view override returns (uint256) {
        return IERC20(asset()).balanceOf(address(this)) + totalBorrowed + totalInterestAccrued;
    }

    function maxWithdraw(address owner) public view override returns (uint256) {
        uint256 maxAssets = _convertToAssets(balanceOf(owner), Math.Rounding.Floor);
        uint256 available = IERC20(asset()).balanceOf(address(this));
        return maxAssets < available ? maxAssets : available;
    }

    function maxRedeem(address owner) public view override returns (uint256) {
        uint256 maxShares = balanceOf(owner);
        uint256 available = IERC20(asset()).balanceOf(address(this));
        uint256 maxSharesFromAvailable = _convertToShares(available, Math.Rounding.Floor);
        return maxShares < maxSharesFromAvailable ? maxShares : maxSharesFromAvailable;
    }

    // ─── Borrower Functions ──────────────────────────────────────────

    function borrow(uint256 nftTokenId, uint256 amount) external nonReentrant whenNotPaused returns (uint256 loanId) {
        if (amount < minBorrow) revert BelowMinBorrow();
        if (nftToLoan[nftTokenId] != 0) revert NFTAlreadyCollateral();

        (uint256 cardPrice,) = oracle.getPrice(nftTokenId);
        uint256 maxBorrow = cardPrice * maxLTV / BPS;
        if (amount > maxBorrow) revert ExceedsMaxLTV();

        uint256 available = IERC20(asset()).balanceOf(address(this));
        if (amount > available) revert InsufficientLiquidity();

        // Transfer NFT from borrower to this contract
        pokemonNFT.transferFrom(msg.sender, address(this), nftTokenId);

        loanId = nextLoanId++;
        _loans[loanId] = Loan({
            borrower: msg.sender,
            nftTokenId: nftTokenId,
            principal: amount,
            interestAccrued: 0,
            interestPaid: 0,
            startTime: uint40(block.timestamp),
            lastInterestPayment: uint40(block.timestamp),
            active: true
        });
        nftToLoan[nftTokenId] = loanId;

        totalBorrowed += amount;

        IERC20(asset()).safeTransfer(msg.sender, amount);

        emit LoanCreated(loanId, msg.sender, nftTokenId, amount);
    }

    function repay(uint256 loanId) external nonReentrant {
        Loan storage loan = _loans[loanId];
        if (!loan.active) revert LoanNotActive();

        _accrueInterest(loanId);

        uint256 totalDebt = loan.principal + loan.interestAccrued;

        IERC20(asset()).safeTransferFrom(msg.sender, address(this), totalDebt);

        totalBorrowed -= loan.principal;
        totalInterestAccrued -= loan.interestAccrued;

        loan.active = false;
        delete nftToLoan[loan.nftTokenId];

        pokemonNFT.transferFrom(address(this), loan.borrower, loan.nftTokenId);

        emit LoanRepaid(loanId, totalDebt);
    }

    function payInterest(uint256 loanId) external nonReentrant {
        Loan storage loan = _loans[loanId];
        if (!loan.active) revert LoanNotActive();

        _accrueInterest(loanId);

        uint256 interestDue = loan.interestAccrued;
        require(interestDue > 0, "No interest due");

        IERC20(asset()).safeTransferFrom(msg.sender, address(this), interestDue);

        totalInterestAccrued -= interestDue;
        loan.interestPaid += interestDue;
        loan.interestAccrued = 0;
        loan.lastInterestPayment = uint40(block.timestamp);

        emit InterestPaid(loanId, interestDue);
    }

    // ─── Health & Interest ───────────────────────────────────────────

    function healthFactor(uint256 loanId) public view returns (uint256) {
        Loan memory loan = _loans[loanId];
        if (!loan.active) return type(uint256).max;

        uint256 currentInterest = _calculatePendingInterest(loan);
        uint256 totalDebt = loan.principal + loan.interestAccrued + currentInterest;
        if (totalDebt == 0) return type(uint256).max;

        (uint256 cardPrice,) = oracle.getPrice(loan.nftTokenId);
        uint256 collateralValue = cardPrice * liquidationThreshold / BPS;

        return collateralValue * PRECISION / totalDebt;
    }

    function isLiquidatable(uint256 loanId) public view returns (bool) {
        Loan memory loan = _loans[loanId];
        if (!loan.active) return false;

        // Check health factor
        if (healthFactor(loanId) < PRECISION) return true;

        // Check interest grace period
        uint256 currentInterest = _calculatePendingInterest(loan);
        if (loan.interestAccrued + currentInterest > 0) {
            if (block.timestamp > loan.lastInterestPayment + interestGracePeriod) return true;
        }

        // Check max loan duration
        if (block.timestamp > loan.startTime + maxLoanDuration) return true;

        return false;
    }

    function getDebt(uint256 loanId) external view returns (uint256) {
        Loan memory loan = _loans[loanId];
        uint256 currentInterest = _calculatePendingInterest(loan);
        return loan.principal + loan.interestAccrued + currentInterest;
    }

    function getLoan(uint256 loanId) external view returns (Loan memory) {
        return _loans[loanId];
    }

    // ─── Liquidation Interface ───────────────────────────────────────

    function markLoanLiquidating(uint256 loanId) external returns (uint256 nftTokenId, uint256 debt) {
        if (msg.sender != liquidationEngine) revert OnlyLiquidationEngine();

        Loan storage loan = _loans[loanId];
        if (!loan.active) revert LoanNotActive();

        _accrueInterest(loanId);

        debt = loan.principal + loan.interestAccrued;
        nftTokenId = loan.nftTokenId;

        loan.active = false;
        delete nftToLoan[nftTokenId];

        // Transfer NFT to liquidation engine
        pokemonNFT.transferFrom(address(this), liquidationEngine, nftTokenId);

        emit LoanLiquidated(loanId, 0); // auctionId set by LiquidationEngine
    }

    function settleLiquidation(uint256 loanId, uint256 usdcReceived) external {
        if (msg.sender != liquidationEngine) revert OnlyLiquidationEngine();

        Loan storage loan = _loans[loanId];
        uint256 debt = loan.principal + loan.interestAccrued;

        if (usdcReceived >= debt) {
            // Full recovery — surplus goes to borrower
            totalBorrowed -= loan.principal;
            totalInterestAccrued -= loan.interestAccrued;
            uint256 surplus = usdcReceived - debt;
            if (surplus > 0) {
                IERC20(asset()).safeTransfer(loan.borrower, surplus);
            }
        } else {
            // Bad debt socialized across lenders via reduced share value
            totalBorrowed -= loan.principal;
            totalInterestAccrued -= loan.interestAccrued;
        }

        loan.interestAccrued = 0;
        loan.principal = 0;
    }

    // ─── Internal ────────────────────────────────────────────────────

    function _accrueInterest(uint256 loanId) internal {
        Loan storage loan = _loans[loanId];
        uint256 pending = _calculatePendingInterest(loan);
        if (pending > 0) {
            loan.interestAccrued += pending;
            totalInterestAccrued += pending;
        }
    }

    function _calculatePendingInterest(Loan memory loan) internal view returns (uint256) {
        if (!loan.active || loan.principal == 0) return 0;
        uint256 elapsed = block.timestamp - loan.startTime;
        uint256 totalInterest = loan.principal * interestRateBPS * elapsed / (SECONDS_PER_YEAR * BPS);
        uint256 alreadyAccounted = loan.interestAccrued + loan.interestPaid;
        if (totalInterest <= alreadyAccounted) return 0;
        return totalInterest - alreadyAccounted;
    }

    // ─── Admin ───────────────────────────────────────────────────────

    function setLiquidationEngine(address _engine) external onlyOwner {
        liquidationEngine = _engine;
    }

    function setMaxLTV(uint256 _maxLTV) external onlyOwner {
        require(_maxLTV <= 8000, "LTV too high");
        maxLTV = _maxLTV;
    }

    function setLiquidationThreshold(uint256 _threshold) external onlyOwner {
        require(_threshold > maxLTV && _threshold <= 9000, "Invalid threshold");
        liquidationThreshold = _threshold;
    }

    function setInterestRate(uint256 _rateBPS) external onlyOwner {
        require(_rateBPS <= 5000, "Rate too high");
        interestRateBPS = _rateBPS;
    }

    function pause() external onlyOwner {
        _pause();
    }

    function unpause() external onlyOwner {
        _unpause();
    }

    // ─── ERC721 Receiver ─────────────────────────────────────────────

    function onERC721Received(address, address, uint256, bytes calldata) external pure returns (bytes4) {
        return IERC721Receiver.onERC721Received.selector;
    }
}
