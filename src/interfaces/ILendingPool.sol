// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ILendingPool {
    struct Loan {
        address borrower;
        uint256 nftTokenId;
        uint256 principal;
        uint256 interestAccrued;
        uint256 interestPaid; // cumulative interest already settled
        uint40 startTime;
        uint40 lastInterestPayment;
        bool active;
    }

    event LoanCreated(uint256 indexed loanId, address indexed borrower, uint256 nftTokenId, uint256 principal);
    event LoanRepaid(uint256 indexed loanId, uint256 totalPaid);
    event InterestPaid(uint256 indexed loanId, uint256 amount);
    event LoanLiquidated(uint256 indexed loanId, uint256 auctionId);

    function borrow(uint256 nftTokenId, uint256 amount) external returns (uint256 loanId);
    function repay(uint256 loanId) external;
    function payInterest(uint256 loanId) external;
    function healthFactor(uint256 loanId) external view returns (uint256);
    function getLoan(uint256 loanId) external view returns (Loan memory);
    function getDebt(uint256 loanId) external view returns (uint256);
}
