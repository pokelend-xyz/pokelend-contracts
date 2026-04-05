// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Test, console} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {LiquidationEngine} from "../src/LiquidationEngine.sol";
import {CardPriceOracle} from "../src/CardPriceOracle.sol";
import {ICardPriceOracle} from "../src/interfaces/ICardPriceOracle.sol";

// ─── Mock Contracts ──────────────────────────────────────────────────

contract MockUSDC is ERC20 {
    constructor() ERC20("USD Coin", "USDC") {}

    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

contract MockPokemonNFT is ERC721 {
    uint256 private _nextId = 1;

    constructor() ERC721("Courtyard Pokemon", "CPKMN") {}

    function mint(address to) external returns (uint256) {
        uint256 id = _nextId++;
        _mint(to, id);
        return id;
    }
}

/// @dev Minimal mock oracle that bypasses Chainlink Functions for testing
contract MockCardPriceOracle is ICardPriceOracle {
    mapping(uint256 => PriceData) public prices;
    mapping(uint256 => uint256) public registry;

    function setPrice(uint256 tokenId, uint256 price) external {
        prices[tokenId] = PriceData({price: price, timestamp: uint40(block.timestamp)});
        emit PriceUpdated(tokenId, price, uint40(block.timestamp));
    }

    function getPrice(uint256 tokenId) external view returns (uint256 price, uint40 timestamp) {
        PriceData memory data = prices[tokenId];
        require(data.timestamp != 0, "No price");
        return (data.price, data.timestamp);
    }

    function registerCard(uint256 tokenId, uint256 priceChartingId) external {
        registry[tokenId] = priceChartingId;
        emit CardRegistered(tokenId, priceChartingId);
    }

    function isCardRegistered(uint256 tokenId) external view returns (bool) {
        return registry[tokenId] != 0;
    }

    function requestPrice(uint256) external pure returns (bytes32) {
        return bytes32(0);
    }
}

// ─── Test Suite ──────────────────────────────────────────────────────

contract LendingPoolTest is Test {
    MockUSDC usdc;
    MockPokemonNFT nft;
    MockCardPriceOracle oracle;
    LendingPool pool;
    LiquidationEngine engine;

    address lender = makeAddr("lender");
    address borrower = makeAddr("borrower");
    address liquidator = makeAddr("liquidator");

    uint256 constant CARD_PRICE = 1000_000000; // $1000
    uint256 constant DEPOSIT_AMOUNT = 10_000_000000; // $10,000

    function setUp() public {
        usdc = new MockUSDC();
        nft = new MockPokemonNFT();
        oracle = new MockCardPriceOracle();

        pool = new LendingPool(IERC20(address(usdc)), ICardPriceOracle(address(oracle)), IERC721(address(nft)));
        engine = new LiquidationEngine(
            pool, ICardPriceOracle(address(oracle)), IERC721(address(nft)), IERC20(address(usdc))
        );

        pool.setLiquidationEngine(address(engine));

        // Fund lender and deposit into pool
        usdc.mint(lender, DEPOSIT_AMOUNT);
        vm.startPrank(lender);
        usdc.approve(address(pool), type(uint256).max);
        pool.deposit(DEPOSIT_AMOUNT, lender);
        vm.stopPrank();

        // Fund liquidator
        usdc.mint(liquidator, DEPOSIT_AMOUNT);
        vm.prank(liquidator);
        usdc.approve(address(engine), type(uint256).max);
    }

    // ─── Helpers ─────────────────────────────────────────────────────

    function _mintAndPriceCard(address to, uint256 price) internal returns (uint256 tokenId) {
        tokenId = nft.mint(to);
        oracle.setPrice(tokenId, price);
    }

    function _createLoan(uint256 tokenId, uint256 amount) internal returns (uint256 loanId) {
        vm.startPrank(borrower);
        nft.approve(address(pool), tokenId);
        usdc.approve(address(pool), type(uint256).max);
        loanId = pool.borrow(tokenId, amount);
        vm.stopPrank();
    }

    // ─── Lender Tests ────────────────────────────────────────────────

    function test_deposit() public view {
        assertEq(pool.totalAssets(), DEPOSIT_AMOUNT);
        assertGt(pool.balanceOf(lender), 0);
    }

    function test_withdraw() public {
        uint256 shares = pool.balanceOf(lender);
        vm.prank(lender);
        pool.redeem(shares, lender, lender);
        assertEq(usdc.balanceOf(lender), DEPOSIT_AMOUNT);
    }

    function test_withdrawCappedAtAvailableLiquidity() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 400_000000); // borrow $400

        // Lender can only withdraw idle USDC (total - borrowed)
        uint256 maxW = pool.maxWithdraw(lender);
        assertLe(maxW, DEPOSIT_AMOUNT - 400_000000);
    }

    // ─── Borrow Tests ────────────────────────────────────────────────

    function test_borrow() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        uint256 borrowAmount = 500_000000; // $500 = 50% of $1000

        uint256 loanId = _createLoan(tokenId, borrowAmount);

        assertEq(usdc.balanceOf(borrower), borrowAmount);
        assertEq(nft.ownerOf(tokenId), address(pool));
        assertEq(pool.totalBorrowed(), borrowAmount);

        LendingPool.Loan memory loan = pool.getLoan(loanId);
        assertEq(loan.borrower, borrower);
        assertEq(loan.principal, borrowAmount);
        assertTrue(loan.active);
    }

    function test_borrowRevertsExceedsLTV() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);

        vm.startPrank(borrower);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(LendingPool.ExceedsMaxLTV.selector);
        pool.borrow(tokenId, 501_000000); // $501 > 50% of $1000
        vm.stopPrank();
    }

    function test_borrowRevertsBelowMinimum() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);

        vm.startPrank(borrower);
        nft.approve(address(pool), tokenId);
        vm.expectRevert(LendingPool.BelowMinBorrow.selector);
        pool.borrow(tokenId, 49_000000); // $49 < $50 minimum
        vm.stopPrank();
    }

    function test_borrowRevertsNFTAlreadyCollateral() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 200_000000);

        // Try to borrow again with same NFT (pool owns it now, so transferFrom would fail)
        vm.startPrank(borrower);
        vm.expectRevert(); // Will revert because NFT is already locked
        pool.borrow(tokenId, 100_000000);
        vm.stopPrank();
    }

    // ─── Repay Tests ─────────────────────────────────────────────────

    function test_repay() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        uint256 loanId = _createLoan(tokenId, 500_000000);

        // Fast forward 30 days for interest
        vm.warp(block.timestamp + 30 days);

        uint256 debt = pool.getDebt(loanId);
        assertGt(debt, 500_000000); // Should include interest

        // Mint extra USDC for interest
        usdc.mint(borrower, debt);

        vm.startPrank(borrower);
        usdc.approve(address(pool), debt);
        pool.repay(loanId);
        vm.stopPrank();

        assertEq(nft.ownerOf(tokenId), borrower); // NFT returned
        LendingPool.Loan memory loan = pool.getLoan(loanId);
        assertFalse(loan.active);
    }

    // ─── Interest Tests ──────────────────────────────────────────────

    function test_interestAccrual() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        // After 1 year at 12% APR: $500 * 0.12 = $60
        vm.warp(block.timestamp + 365 days);

        uint256 debt = pool.getDebt(1);
        // Allow 1 USDC tolerance for rounding
        assertApproxEqAbs(debt, 560_000000, 1_000000);
    }

    function test_payInterest() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        uint256 loanId = _createLoan(tokenId, 500_000000);

        vm.warp(block.timestamp + 30 days);

        uint256 debtBefore = pool.getDebt(loanId);
        uint256 interestDue = debtBefore - 500_000000;

        usdc.mint(borrower, interestDue);

        vm.startPrank(borrower);
        usdc.approve(address(pool), interestDue);
        pool.payInterest(loanId);
        vm.stopPrank();

        // Debt should be back to ~principal after paying interest
        uint256 debtAfter = pool.getDebt(loanId);
        assertApproxEqAbs(debtAfter, 500_000000, 100); // tiny rounding
    }

    // ─── Health Factor Tests ─────────────────────────────────────────

    function test_healthFactorHealthy() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 300_000000); // 30% LTV, well under 65% threshold

        uint256 hf = pool.healthFactor(1);
        assertGt(hf, 1e18); // > 1.0
    }

    function test_healthFactorUnhealthy() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000); // 50% LTV

        // Price drops to $600 → collateral value = $600 * 65% = $390 < $500 debt
        oracle.setPrice(tokenId, 600_000000);

        uint256 hf = pool.healthFactor(1);
        assertLt(hf, 1e18); // < 1.0
    }

    // ─── Liquidation Tests ───────────────────────────────────────────

    function test_liquidationOnPriceDrop() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        // Price crashes to $600
        oracle.setPrice(tokenId, 600_000000);

        assertTrue(pool.isLiquidatable(1));

        // Trigger liquidation
        uint256 auctionId = engine.triggerLiquidation(1);

        // Bid immediately (at ~150% of $600 = $900)
        uint256 price = engine.getCurrentPrice(auctionId);
        assertGt(price, 0);

        usdc.mint(liquidator, price);
        vm.prank(liquidator);
        engine.bid(auctionId);

        assertEq(nft.ownerOf(tokenId), liquidator);
    }

    function test_liquidationOnMissedInterest() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        // Fast forward past grace period (30 days)
        vm.warp(block.timestamp + 31 days);

        assertTrue(pool.isLiquidatable(1));
    }

    function test_liquidationOnExpiry() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        // Fast forward past max loan duration (180 days)
        vm.warp(block.timestamp + 181 days);

        assertTrue(pool.isLiquidatable(1));
    }

    function test_cannotLiquidateHealthyLoan() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 300_000000);

        assertFalse(pool.isLiquidatable(1));

        vm.expectRevert(LiquidationEngine.LoanNotLiquidatable.selector);
        engine.triggerLiquidation(1);
    }

    // ─── Dutch Auction Tests ─────────────────────────────────────────

    function test_dutchAuctionPriceDeclines() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        oracle.setPrice(tokenId, 600_000000);
        uint256 auctionId = engine.triggerLiquidation(1);

        uint256 priceAtStart = engine.getCurrentPrice(auctionId);

        vm.warp(block.timestamp + 3 hours); // halfway
        uint256 priceAtHalf = engine.getCurrentPrice(auctionId);

        assertLt(priceAtHalf, priceAtStart);
        assertApproxEqRel(priceAtHalf, priceAtStart / 2, 0.01e18);
    }

    function test_dutchAuctionExpires() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        oracle.setPrice(tokenId, 600_000000);
        uint256 auctionId = engine.triggerLiquidation(1);

        vm.warp(block.timestamp + 7 hours); // past 6h duration

        vm.prank(liquidator);
        vm.expectRevert(LiquidationEngine.AuctionExpired.selector);
        engine.bid(auctionId);
    }

    function test_surplusGoesToBorrower() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 200_000000); // borrow $200

        // Price stays at $1000, but loan expires
        vm.warp(block.timestamp + 181 days);

        uint256 auctionId = engine.triggerLiquidation(1);

        // Bid immediately at ~$1500 (150% of $1000)
        uint256 price = engine.getCurrentPrice(auctionId);
        usdc.mint(liquidator, price);

        uint256 borrowerBalBefore = usdc.balanceOf(borrower);
        vm.prank(liquidator);
        engine.bid(auctionId);

        // Borrower should receive surplus (auction price - debt)
        uint256 borrowerBalAfter = usdc.balanceOf(borrower);
        assertGt(borrowerBalAfter, borrowerBalBefore);
    }

    // ─── Share Value Tests ───────────────────────────────────────────

    function test_shareValueIncreasesWithInterest() public {
        uint256 tokenId = _mintAndPriceCard(borrower, CARD_PRICE);
        _createLoan(tokenId, 500_000000);

        uint256 sharesBefore = pool.previewRedeem(pool.balanceOf(lender));

        vm.warp(block.timestamp + 90 days);

        // Accrue interest by paying it
        uint256 debt = pool.getDebt(1);
        uint256 interest = debt - 500_000000;
        usdc.mint(borrower, interest);
        vm.startPrank(borrower);
        usdc.approve(address(pool), interest);
        pool.payInterest(1);
        vm.stopPrank();

        uint256 sharesAfter = pool.previewRedeem(pool.balanceOf(lender));
        assertGt(sharesAfter, sharesBefore);
    }
}
