// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {FunctionsClient} from "@chainlink/contracts/src/v0.8/functions/v1_3_0/FunctionsClient.sol";
import {FunctionsRequest} from "@chainlink/contracts/src/v0.8/functions/v1_0_0/libraries/FunctionsRequest.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {ICardPriceOracle} from "./interfaces/ICardPriceOracle.sol";

/// @title CardPriceOracle
/// @notice Chainlink Functions oracle that fetches Pokemon card prices from PriceCharting
/// @dev Uses an on-chain registry of tokenId → PriceCharting productId mappings
contract CardPriceOracle is ICardPriceOracle, FunctionsClient, AccessControl {
    using FunctionsRequest for FunctionsRequest.Request;

    bytes32 public constant ADMIN_ROLE = keccak256("ADMIN_ROLE");

    uint256 public constant MAX_PRICE_AGE = 7 days;
    uint256 public constant MIN_PRICE = 50_000000; // $50 in USDC decimals

    // Chainlink Functions config
    bytes32 public donId;
    uint64 public subscriptionId;
    uint32 public callbackGasLimit;
    string public source; // JS source code for Chainlink Functions

    // Card registry: tokenId → PriceCharting product ID
    mapping(uint256 => uint256) public cardRegistry;

    // Price storage: tokenId → PriceData
    mapping(uint256 => PriceData) internal _prices;

    // Request tracking: requestId → tokenId
    mapping(bytes32 => uint256) internal _pendingRequests;

    constructor(
        address _router,
        bytes32 _donId,
        uint64 _subscriptionId,
        uint32 _callbackGasLimit,
        string memory _source
    ) FunctionsClient(_router) {
        _grantRole(DEFAULT_ADMIN_ROLE, msg.sender);
        _grantRole(ADMIN_ROLE, msg.sender);

        donId = _donId;
        subscriptionId = _subscriptionId;
        callbackGasLimit = _callbackGasLimit;
        source = _source;
    }

    // ─── Card Registry ───────────────────────────────────────────────

    function registerCard(uint256 tokenId, uint256 priceChartingId) external onlyRole(ADMIN_ROLE) {
        require(priceChartingId != 0, "Invalid product ID");
        cardRegistry[tokenId] = priceChartingId;
        emit CardRegistered(tokenId, priceChartingId);
    }

    function isCardRegistered(uint256 tokenId) external view returns (bool) {
        return cardRegistry[tokenId] != 0;
    }

    // ─── Price Requests ──────────────────────────────────────────────

    function requestPrice(uint256 tokenId) external returns (bytes32 requestId) {
        require(cardRegistry[tokenId] != 0, "Card not registered");

        FunctionsRequest.Request memory req;
        req.initializeRequestForInlineJavaScript(source);

        string[] memory args = new string[](1);
        args[0] = _uint256ToString(cardRegistry[tokenId]);
        req.setArgs(args);

        requestId = _sendRequest(req.encodeCBOR(), subscriptionId, callbackGasLimit, donId);
        _pendingRequests[requestId] = tokenId;

        emit PriceRequested(tokenId, requestId);
    }

    function _fulfillRequest(bytes32 requestId, bytes memory response, bytes memory err) internal override {
        uint256 tokenId = _pendingRequests[requestId];
        require(tokenId != 0, "Unknown request");
        delete _pendingRequests[requestId];

        if (err.length > 0) {
            return; // Silent fail — price stays at previous value
        }

        uint256 price = abi.decode(response, (uint256));
        if (price >= MIN_PRICE) {
            _prices[tokenId] = PriceData({price: price, timestamp: uint40(block.timestamp)});
            emit PriceUpdated(tokenId, price, uint40(block.timestamp));
        }
    }

    // ─── Admin Price Override ────────────────────────────────────────

    function setPrice(uint256 tokenId, uint256 price) external onlyRole(ADMIN_ROLE) {
        require(price >= MIN_PRICE, "Price below minimum");
        _prices[tokenId] = PriceData({price: price, timestamp: uint40(block.timestamp)});
        emit PriceUpdated(tokenId, price, uint40(block.timestamp));
    }

    // ─── Price Getters ───────────────────────────────────────────────

    function getPrice(uint256 tokenId) external view returns (uint256 price, uint40 timestamp) {
        PriceData memory data = _prices[tokenId];
        require(data.timestamp != 0, "No price available");
        require(block.timestamp - data.timestamp <= MAX_PRICE_AGE, "Price is stale");
        return (data.price, data.timestamp);
    }

    // ─── Admin Config ────────────────────────────────────────────────

    function setSource(string memory _source) external onlyRole(ADMIN_ROLE) {
        source = _source;
    }

    function setDonId(bytes32 _donId) external onlyRole(ADMIN_ROLE) {
        donId = _donId;
    }

    function setSubscriptionId(uint64 _subscriptionId) external onlyRole(ADMIN_ROLE) {
        subscriptionId = _subscriptionId;
    }

    function setCallbackGasLimit(uint32 _callbackGasLimit) external onlyRole(ADMIN_ROLE) {
        callbackGasLimit = _callbackGasLimit;
    }

    // ─── Helpers ─────────────────────────────────────────────────────

    function _uint256ToString(uint256 value) internal pure returns (string memory) {
        if (value == 0) return "0";
        uint256 temp = value;
        uint256 digits;
        while (temp != 0) {
            digits++;
            temp /= 10;
        }
        bytes memory buffer = new bytes(digits);
        while (value != 0) {
            digits--;
            buffer[digits] = bytes1(uint8(48 + (value % 10)));
            value /= 10;
        }
        return string(buffer);
    }
}
