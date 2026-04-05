// Chainlink Functions source code for fetching Pokemon card prices from PriceCharting
// Args: [0] = PriceCharting product ID, [1] = PSA grade (1-10)
// Secrets: priceChartingApiKey
//
// Returns: uint256 price in USDC 6-decimal format (e.g., 50000000 = $50.00)

const productId = args[0];
const grade = args[1] || "10"; // Default to PSA 10

if (!productId) {
  throw Error("Missing PriceCharting product ID");
}

// PriceCharting API key from encrypted secrets
const apiKey = secrets.priceChartingApiKey;
if (!apiKey) {
  throw Error("Missing PriceCharting API key");
}

// Fetch product pricing from PriceCharting
const response = await Functions.makeHttpRequest({
  url: `https://www.pricecharting.com/api/product`,
  params: {
    t: apiKey,
    id: productId,
  },
  timeout: 9000,
});

if (response.error) {
  throw Error(`PriceCharting API error: ${response.error}`);
}

const data = response.data;

// Map PSA grade to PriceCharting field name
// PriceCharting uses legacy video game field names for card grades
const gradeToField = {
  "0": "loose-price",       // Ungraded / raw
  "7": "cib-price",         // PSA 7
  "8": "new-price",         // PSA 8
  "9": "graded-price",      // PSA 9
  "9.5": "box-only-price",  // BGS 9.5
  "10": "manual-only-price", // PSA 10
};

const field = gradeToField[grade];
if (!field) {
  throw Error(`Unsupported grade: ${grade}. Supported: ${Object.keys(gradeToField).join(", ")}`);
}

// PriceCharting returns prices in pennies (integer cents)
const priceInPennies = data[field];

if (!priceInPennies || priceInPennies <= 0) {
  throw Error(`No price data for grade ${grade} (field: ${field})`);
}

// Convert pennies to USDC 6-decimal format
// $429.95 = 42995 pennies = 429_950000 USDC units
const priceInUsdcUnits = Math.round(priceInPennies * 10000);

// Encode as uint256 (32 bytes big-endian)
return Functions.encodeUint256(priceInUsdcUnits);
