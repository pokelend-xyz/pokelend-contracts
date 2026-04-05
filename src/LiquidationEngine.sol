// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {IERC721Receiver} from "@openzeppelin/contracts/token/ERC721/IERC721Receiver.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Ownable2Step, Ownable} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {ICardPriceOracle} from "./interfaces/ICardPriceOracle.sol";
import {LendingPool} from "./LendingPool.sol";

/// @title LiquidationEngine
/// @notice Dutch auction liquidation for unhealthy Pokemon card NFT loans
contract LiquidationEngine is ReentrancyGuard, Pausable, Ownable2Step, IERC721Receiver {
    using SafeERC20 for IERC20;

    // ─── Structs ─────────────────────────────────────────────────────

    struct Auction {
        uint256 loanId;
        uint256 nftTokenId;
        uint256 debtAmount;
        uint256 startPrice;
        address borrower;
        uint40 startTime;
        bool settled;
    }

    // ─── State ───────────────────────────────────────────────────────

    LendingPool public immutable lendingPool;
    ICardPriceOracle public immutable oracle;
    IERC721 public immutable pokemonNFT;
    IERC20 public immutable usdc;

    uint256 public auctionDuration = 6 hours;
    uint256 public startPriceMultiplier = 15000; // 150% in BPS

    uint256 public nextAuctionId = 1;
    mapping(uint256 => Auction) public auctions;

    // ─── Events ──────────────────────────────────────────────────────

    event AuctionCreated(uint256 indexed auctionId, uint256 indexed loanId, uint256 nftTokenId, uint256 startPrice);
    event AuctionSettled(uint256 indexed auctionId, address indexed buyer, uint256 price);

    // ─── Errors ──────────────────────────────────────────────────────

    error LoanNotLiquidatable();
    error AuctionAlreadySettled();
    error AuctionExpired();

    // ─── Constructor ─────────────────────────────────────────────────

    constructor(
        LendingPool _lendingPool,
        ICardPriceOracle _oracle,
        IERC721 _pokemonNFT,
        IERC20 _usdc
    ) Ownable(msg.sender) {
        lendingPool = _lendingPool;
        oracle = _oracle;
        pokemonNFT = _pokemonNFT;
        usdc = _usdc;
    }

    // ─── Liquidation ─────────────────────────────────────────────────

    /// @notice Trigger liquidation of an unhealthy loan. Anyone can call this (permissionless keeper).
    function triggerLiquidation(uint256 loanId) external nonReentrant whenNotPaused returns (uint256 auctionId) {
        if (!lendingPool.isLiquidatable(loanId)) revert LoanNotLiquidatable();

        // Get oracle price for starting auction price
        LendingPool.Loan memory loan = lendingPool.getLoan(loanId);
        (uint256 cardPrice,) = oracle.getPrice(loan.nftTokenId);
        uint256 startPrice = cardPrice * startPriceMultiplier / 10_000;

        // Mark loan as liquidating in the pool — transfers NFT here
        (uint256 nftTokenId, uint256 debt) = lendingPool.markLoanLiquidating(loanId);

        auctionId = nextAuctionId++;
        auctions[auctionId] = Auction({
            loanId: loanId,
            nftTokenId: nftTokenId,
            debtAmount: debt,
            startPrice: startPrice,
            borrower: loan.borrower,
            startTime: uint40(block.timestamp),
            settled: false
        });

        emit AuctionCreated(auctionId, loanId, nftTokenId, startPrice);
    }

    /// @notice Buy the NFT at the current Dutch auction price
    function bid(uint256 auctionId) external nonReentrant whenNotPaused {
        Auction storage auction = auctions[auctionId];
        if (auction.settled) revert AuctionAlreadySettled();
        if (block.timestamp > auction.startTime + auctionDuration) revert AuctionExpired();

        uint256 price = getCurrentPrice(auctionId);

        auction.settled = true;

        // Collect USDC from buyer
        usdc.safeTransferFrom(msg.sender, address(this), price);

        // Transfer NFT to buyer
        pokemonNFT.transferFrom(address(this), msg.sender, auction.nftTokenId);

        // Send USDC to lending pool and settle
        uint256 toPool = price < auction.debtAmount ? price : auction.debtAmount;
        usdc.safeTransfer(address(lendingPool), toPool);

        // Surplus goes to the original borrower
        if (price > auction.debtAmount) {
            usdc.safeTransfer(auction.borrower, price - auction.debtAmount);
        }

        // Notify pool of settlement
        lendingPool.settleLiquidation(auction.loanId, toPool);

        emit AuctionSettled(auctionId, msg.sender, price);
    }

    // ─── View ────────────────────────────────────────────────────────

    /// @notice Get the current Dutch auction price (linearly declining)
    function getCurrentPrice(uint256 auctionId) public view returns (uint256) {
        Auction memory auction = auctions[auctionId];
        if (auction.settled) return 0;

        uint256 elapsed = block.timestamp - auction.startTime;
        if (elapsed >= auctionDuration) return 0;

        return auction.startPrice - (auction.startPrice * elapsed / auctionDuration);
    }

    // ─── Admin ───────────────────────────────────────────────────────

    function setAuctionDuration(uint256 _duration) external onlyOwner {
        require(_duration >= 1 hours && _duration <= 24 hours, "Invalid duration");
        auctionDuration = _duration;
    }

    function setStartPriceMultiplier(uint256 _multiplier) external onlyOwner {
        require(_multiplier >= 10000 && _multiplier <= 30000, "Invalid multiplier");
        startPriceMultiplier = _multiplier;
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
