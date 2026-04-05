// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

interface ICardPriceOracle {
    struct PriceData {
        uint256 price; // USDC 6 decimals
        uint40 timestamp;
    }

    event PriceUpdated(uint256 indexed tokenId, uint256 price, uint40 timestamp);
    event PriceRequested(uint256 indexed tokenId, bytes32 requestId);
    event CardRegistered(uint256 indexed tokenId, uint256 priceChartingId);

    function getPrice(uint256 tokenId) external view returns (uint256 price, uint40 timestamp);
    function requestPrice(uint256 tokenId) external returns (bytes32 requestId);
    function setPrice(uint256 tokenId, uint256 price) external;
    function registerCard(uint256 tokenId, uint256 priceChartingId) external;
    function isCardRegistered(uint256 tokenId) external view returns (bool);
}
