// SPDX-License-Identifier: MIT
pragma solidity ^0.8.24;

import {Script, console} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {CardPriceOracle} from "../src/CardPriceOracle.sol";
import {LendingPool} from "../src/LendingPool.sol";
import {LiquidationEngine} from "../src/LiquidationEngine.sol";
import {ICardPriceOracle} from "../src/interfaces/ICardPriceOracle.sol";

contract DeployLendingScript is Script {
    // Polygon addresses
    address constant USDC_E = 0x2791Bca1f2de4661ED88A30C99A7a9449Aa84174;
    address constant COURTYARD_NFT = 0x251BE3A17Af4892035C37ebf5890F4a4D889dcAD;

    // Chainlink Functions on Polygon
    address constant CHAINLINK_FUNCTIONS_ROUTER = 0xdc2AAF042Aeff2E68B3e8E33F19e4B9fA7C73F10;
    bytes32 constant DON_ID = 0x66756e2d706f6c79676f6e2d6d61696e6e65742d310000000000000000000000; // fun-polygon-mainnet-1

    function run() external {
        uint256 deployerKey = vm.envUint("PRIVATE_KEY");
        uint64 subId = uint64(vm.envUint("CHAINLINK_SUB_ID"));
        string memory source = vm.readFile("script/chainlink-functions/getPokemonPrice.js");

        vm.startBroadcast(deployerKey);

        // 1. Deploy Oracle
        CardPriceOracle oracle = new CardPriceOracle(
            CHAINLINK_FUNCTIONS_ROUTER,
            DON_ID,
            subId,
            300_000, // 300k callback gas limit
            source
        );
        console.log("CardPriceOracle:", address(oracle));

        // 2. Deploy LendingPool
        LendingPool pool = new LendingPool(
            IERC20(USDC_E),
            ICardPriceOracle(address(oracle)),
            IERC721(COURTYARD_NFT)
        );
        console.log("LendingPool:", address(pool));

        // 3. Deploy LiquidationEngine
        LiquidationEngine engine = new LiquidationEngine(
            pool,
            ICardPriceOracle(address(oracle)),
            IERC721(COURTYARD_NFT),
            IERC20(USDC_E)
        );
        console.log("LiquidationEngine:", address(engine));

        // 4. Wire up liquidation engine
        pool.setLiquidationEngine(address(engine));

        vm.stopBroadcast();

        console.log("Deployment complete!");
    }
}
