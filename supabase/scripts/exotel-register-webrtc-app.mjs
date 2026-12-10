// One-time Exotel WebRTC "Register App" call.
//
// Run this YOURSELF, once, to obtain the WebRTC AppID/AppSecret that
// supabase/functions/exotel-call-token/index.ts needs as EXOTEL_APP_ID /
// EXOTEL_APP_SECRET. This is NOT the App Bazaar numeric id (115723) --
// that is a separate, unrelated concept. See the header comment in
// exotel-call-token/index.ts for the full documented flow and sources
// (https://developer.exotel.com/docs/ip-pstn-webrtc/).
//
// This script never prints EXOTEL_CUSTOMER_SECRET, EXOTEL_API_KEY, or
// EXOTEL_API_TOKEN. It prints the new AppID and AppSecret ONCE to your own
// terminal -- Exotel only returns AppSecret at creation time, so copy it
// immediately into `supabase secrets set` (see the final line this script
// prints) before closing the terminal.
//
// Required in your shell environment or .env.local (never pasted into
// chat with Claude):
//   EXOTEL_CUSTOMER_ID       the WebRTC "Customer" id from Exotel account
//                            activation (NOT the Exotel Account SID)
//   EXOTEL_CUSTOMER_SECRET   the matching Customer secret
//   EXOTEL_API_KEY           this organisation's Exotel API key (dashboard)
//   EXOTEL_API_TOKEN         this organisation's Exotel API token (dashboard)
//   EXOTEL_ACCOUNT_SID       this organisation's Exotel Account SID
//                            (defaults to "jeevijaytechnologies1m" if unset)
//   EXOTEL_APP_NAME          optional, defaults to "HRMS Sales CRM"
//
// Usage (PowerShell):
//   $env:EXOTEL_CUSTOMER_ID="..."; $env:EXOTEL_CUSTOMER_SECRET="..."; node supabase/scripts/exotel-register-webrtc-app.mjs
//
// This script makes ONE real network call to Exotel (POST .../v2/integrations/app)
// with IsActive: true, which registers a real WebRTC application on your
// Exotel account. It does not purchase anything, send any email, or touch
// Supabase. Run it only when you intend to actually register the app.

import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";

function loadLocalEnv() {
  const envPath = resolve(fileURLToPath(new URL("../..", import.meta.url)), ".env.local");
  try {
    for (const line of readFileSync(envPath, "utf8").split(/\r?\n/)) {
      const match = line.match(/^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)\s*$/);
      if (!match || match[1] in process.env) continue;
      process.env[match[1]] = match[2].replace(/^(['"])(.*)\1$/, "$2");
    }
  } catch {
    // The shell may provide the variables directly; keep that path working.
  }
}

loadLocalEnv();

const customerId = process.env.EXOTEL_CUSTOMER_ID;
const customerSecret = process.env.EXOTEL_CUSTOMER_SECRET;
const apiKey = process.env.EXOTEL_API_KEY;
const apiToken = process.env.EXOTEL_API_TOKEN;
const accountSid = process.env.EXOTEL_ACCOUNT_SID ?? "jeevijaytechnologies1m";
const appName = process.env.EXOTEL_APP_NAME ?? "HRMS Sales CRM";

const missing = [];
if (!customerId) missing.push("EXOTEL_CUSTOMER_ID");
if (!customerSecret) missing.push("EXOTEL_CUSTOMER_SECRET");
if (!apiKey) missing.push("EXOTEL_API_KEY");
if (!apiToken) missing.push("EXOTEL_API_TOKEN");
if (missing.length > 0) {
  console.error(
    `Missing required environment variable(s): ${missing.join(", ")}.\n` +
      "Set them in your shell or .env.local before running this script. Values are never printed.",
  );
  process.exit(1);
}

const ICORE_BASE = "https://integrationscore.mum1.exotel.com/v2/integrations";

async function mintCustomerToken() {
  const response = await fetch(`${ICORE_BASE}/token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ Id: customerId, Secret: customerSecret, Entity: "customer" }),
  });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok || payload.Status !== "Success" || !payload.Data) {
    throw new Error(
      `Customer token request failed (HTTP ${response.status}): ${JSON.stringify(payload.Error ?? payload)}`,
    );
  }
  return payload.Data;
}

async function registerApp(customerToken) {
  const response = await fetch(`${ICORE_BASE}/app`, {
    method: "POST",
    headers: { Authorization: customerToken, "Content-Type": "application/json" },
    body: JSON.stringify({
      AppName: appName,
      ExotelAccountSid: accountSid,
      ExotelApiKey: apiKey,
      ExotelApiToken: apiToken,
      ExotelDomain: "mumbai",
      IsActive: true,
    }),
  });
  const payload = await response.json().catch(() => ({}));
  if (!response.ok || payload.Status !== "Success" || !payload.Data) {
    throw new Error(
      `App registration failed (HTTP ${response.status}): ${JSON.stringify(payload.Error ?? payload)}`,
    );
  }
  return payload.Data;
}

try {
  console.log(`Requesting a customer token for account ${accountSid}...`);
  const customerToken = await mintCustomerToken();
  console.log("Customer token obtained. Registering WebRTC app...");
  const app = await registerApp(customerToken);

  console.log("\nWebRTC app registered successfully.");
  console.log(`  AppID:        ${app.AppID}`);
  console.log(`  AppSecret:    ${app.AppSecret}`);
  console.log(`  CustomerID:   ${app.CustomerID}`);
  console.log(
    "\nAppSecret is shown ONLY this once by Exotel. Copy both values now, then run:\n",
  );
  console.log(
    `  supabase secrets set EXOTEL_APP_ID="${app.AppID}" EXOTEL_APP_SECRET="${app.AppSecret}" --project-ref qxbgqsmuvdtkewqgrvar\n`,
  );
} catch (error) {
  console.error(`\nRegistration failed: ${error.message}`);
  process.exit(1);
}
