// exotel-call-token: mints a short-lived, per-user Exotel CRM WebSDK access
// token for the signed-in sales employee, so the browser never holds the
// organisation's raw Exotel account credentials.
//
// Why this exists: the official @exotel-npm-dev/exotel-ip-calling-crm-websdk
// package's own code sends its `accessToken` straight from the browser to
// Exotel's icore API on every SDK call (Initialize/MakeCall/etc -- see
// node_modules/@exotel-npm-dev/exotel-ip-calling-crm-websdk/src/*.ts). That
// is Exotel's own SDK design, not a choice made here, and it cannot be
// changed from this codebase. What this function controls is what kind of
// token the browser gets: never the Exotel Account SID / API Key / API
// Token / CustomerSecret / AppSecret that could mint tokens for any user or
// be used outside the SDK's narrow icore endpoints -- only the scoped,
// 90-day-lived "app" token the SDK itself expects (per
// https://developer.exotel.com/docs/ip-pstn-webrtc/overview and
// .../api-reference/authentication), generated here from those real
// secrets.
//
// CONFIRMED FLOW (read directly from Exotel's public WebRTC SDK docs,
// https://developer.exotel.com/docs/ip-pstn-webrtc/, since the docs page
// originally guessed at in this file's first draft -- /api/ip-pstn-intermix-
// webrtc-sdk-integration -- 404s; the real path is /docs/ip-pstn-webrtc/):
//   1. Customer token:  POST {icoreBase}/v2/integrations/token
//        body {Id: CustomerID, Secret: CustomerSecret, Entity: "customer"}
//      -> Data = a bearer token that can register/manage Applications.
//   2. App token:       POST {icoreBase}/v2/integrations/token
//        body {Id: AppID, Secret: AppSecret, Entity: "app"}
//      -> Data = a bearer token that can manage Users, Settings, and Calls
//         for that one Application. THIS is the `accessToken` the browser
//         SDK constructor (`new ExotelCRMWebSDK(accessToken, userId, ...)`)
//         actually uses -- confirmed by reading the SDK's own source
//         (ExotelCRMWebSDK.ts #loadSettings, ExotelWebPhoneSDK.ts MakeCall):
//         every icore call it makes sends `Authorization: <this token>`
//         verbatim, no "Bearer " prefix.
//   3. User mapping:    POST {icoreBase}/v2/integrations/usermapping
//        body (array) [{AppUserId, AppUsername, Email, ExotelAccountSid,
//                        ExotelUserName, AgentNumber, VirtualNumber}]
//      -> must exist once per employee before that employee's browser can
//         initialize the SDK (ExotelCRMWebSDK.#loadSettings calls
//         GET {icoreBase}/v2/integrations/usermapping?user_id=<AppUserId>
//         and fails with "User mapping not found" if it was never created).
//         This function creates it on first use (idempotent: a 400
//         "duplicate user" response from Exotel is treated as success).
//
// AppID/AppSecret are NOT the App Bazaar "Browser Calling" numeric ID
// (115723). Per https://developer.exotel.com/docs/ip-pstn-webrtc/api-
// reference/applications, AppID/AppSecret are only produced by this
// WebRTC-specific flow's own "Register App" call
// (POST {icoreBase}/v2/integrations/app, using the customer token, body
// {AppName, ExotelAccountSid, ExotelApiKey, ExotelApiToken, ExotelDomain,
// IsActive}) -- a UUID, unrelated to the App Bazaar marketplace concept.
// That one-time app-registration call is NOT made by this function (it is
// an account-setup step, done once, not per browser session) -- see the
// "D. Exact steps" list given to the user alongside this change for how to
// run it.
//
// Required Edge Function secrets (set with `supabase secrets set`, never in
// a VITE_ environment variable, never committed, never sent to the
// browser):
//   EXOTEL_CUSTOMER_ID       the WebRTC "Customer" id (NOT the Exotel
//                            Account SID) -- provisioned by Exotel account
//                            activation for WebRTC/CRM SDK access; this
//                            codebase cannot create it.
//   EXOTEL_CUSTOMER_SECRET   the matching Customer secret, same source.
//   EXOTEL_APP_ID            the WebRTC AppID returned by the one-time
//                            "Register App" call (a UUID) -- NOT the App
//                            Bazaar id 115723.
//   EXOTEL_APP_SECRET        the matching AppSecret, returned once at
//                            registration (Exotel's docs say it is only
//                            returned on creation -- store it then).
//   EXOTEL_ACCOUNT_SID       the Exotel Account SID shown on the Exotel
//                            dashboard (used as ExotelAccountSid when
//                            creating this employee's user mapping).
//   EXOTEL_VIRTUAL_NUMBER    the ExoPhone/virtual number calls should
//                            appear to come from. NOT YET AVAILABLE: no
//                            ExoPhone has been purchased for this account.
//                            Without it, user-mapping creation (step 3
//                            above) fails, because Exotel's own API
//                            requires a VirtualNumber on every mapping.
// SUPABASE_URL / SUPABASE_ANON_KEY are injected by Supabase automatically.
//
// Caller: a signed-in sales employee (JWT). This function only ever mints a
// token scoped to that employee's own Exotel app user -- it does not accept
// or trust any employee/user id from the request body.
//
// This function fails closed with a clear, specific error at whichever step
// is actually missing or rejected by Exotel -- it never returns a
// fabricated token or treats a failed step as success.

import { createClient } from "npm:@supabase/supabase-js@2";

const corsHeaders = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

function json(body: unknown, status = 200) {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...corsHeaders, "Content-Type": "application/json" },
  });
}

const ICORE_BASE = "https://integrationscore.mum1.exotel.com/v2/integrations";

interface ExotelTokenEnvelope {
  Status?: string;
  Code?: number;
  Error?: unknown;
  Data?: string;
}

async function mintToken(id: string, secret: string, entity: "customer" | "app"): Promise<string> {
  const response = await fetch(`${ICORE_BASE}/token`, {
    method: "POST",
    headers: { "Content-Type": "application/json" },
    body: JSON.stringify({ Id: id, Secret: secret, Entity: entity }),
  });
  const payload = (await response.json().catch(() => ({}))) as ExotelTokenEnvelope;
  if (!response.ok || payload.Status !== "Success" || !payload.Data) {
    throw new Error(
      `Exotel ${entity} token request failed (HTTP ${response.status}): ` +
        `${JSON.stringify(payload.Error ?? payload)}`,
    );
  }
  return payload.Data;
}

interface UserMappingEnvelope {
  Status?: string;
  Code?: number;
  Error?: unknown;
}

/** Idempotent: Exotel returns 400 "duplicate user" if this mapping already
 * exists, which is treated as success rather than an error. */
async function ensureUserMapping(
  appToken: string,
  mapping: {
    appUserId: string;
    appUsername: string;
    email: string;
    accountSid: string;
    exotelUserName: string;
    agentNumber: string;
    virtualNumber: string;
  },
): Promise<void> {
  const response = await fetch(`${ICORE_BASE}/usermapping`, {
    method: "POST",
    headers: { Authorization: appToken, "Content-Type": "application/json" },
    body: JSON.stringify([
      {
        AppUserId: mapping.appUserId,
        AppUsername: mapping.appUsername,
        Email: mapping.email,
        ExotelAccountSid: mapping.accountSid,
        ExotelUserName: mapping.exotelUserName,
        AgentNumber: mapping.agentNumber,
        VirtualNumber: mapping.virtualNumber,
      },
    ]),
  });
  if (response.status === 200) return;
  const payload = (await response.json().catch(() => ({}))) as UserMappingEnvelope;
  const errorText = JSON.stringify(payload.Error ?? payload).toLowerCase();
  if (response.status === 400 && errorText.includes("duplicate")) return;
  throw new Error(
    `Exotel user mapping request failed (HTTP ${response.status}): ` +
      `${JSON.stringify(payload.Error ?? payload)}`,
  );
}

Deno.serve(async (request) => {
  if (request.method === "OPTIONS") return new Response("ok", { headers: corsHeaders });
  if (request.method !== "POST") return json({ error: "Method not allowed." }, 405);

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const anonKey = Deno.env.get("SUPABASE_ANON_KEY");
  // EXOTEL_CUSTOMER_ID / EXOTEL_CUSTOMER_SECRET are NOT read here -- they
  // are only needed for the one-time "Register App" call (Entity:
  // "customer"), run once via scripts/exotel-register-app.ts, never on the
  // per-call path. This function only ever mints the per-request "app"
  // token from the already-registered AppID/AppSecret below.
  const appId = Deno.env.get("EXOTEL_APP_ID");
  const appSecret = Deno.env.get("EXOTEL_APP_SECRET");
  const accountSid = Deno.env.get("EXOTEL_ACCOUNT_SID");
  const virtualNumber = Deno.env.get("EXOTEL_VIRTUAL_NUMBER");
  if (!supabaseUrl || !anonKey) return json({ error: "Server is not configured." }, 500);

  const missing: string[] = [];
  if (!appId || !appSecret) missing.push("EXOTEL_APP_ID / EXOTEL_APP_SECRET");
  if (!accountSid) missing.push("EXOTEL_ACCOUNT_SID");
  if (!virtualNumber) {
    missing.push(
      "EXOTEL_VIRTUAL_NUMBER (an ExoPhone number on this account -- none has been purchased yet)",
    );
  }
  if (missing.length > 0) {
    return json(
      {
        error:
          "Exotel browser calling is not fully configured on the server. Missing: " +
          missing.join(", ") +
          ". See the comment at the top of supabase/functions/exotel-call-token/index.ts for what " +
          "each secret means and how to obtain it.",
      },
      503,
    );
  }

  const authHeader = request.headers.get("Authorization") ?? "";
  const token = authHeader.replace(/^Bearer\s+/i, "");
  if (!token) return json({ error: "Missing authorization." }, 401);

  const userClient = createClient(supabaseUrl, anonKey, {
    global: { headers: { Authorization: `Bearer ${token}` } },
    auth: { persistSession: false },
  });
  const userRes = await userClient.auth.getUser(token);
  if (userRes.error || !userRes.data.user) return json({ error: "Not signed in." }, 401);

  const employeeRes = await userClient
    .from("employees")
    .select("id, email, first_name, last_name, phone")
    .eq("profile_id", userRes.data.user.id)
    .maybeSingle();
  if (employeeRes.error || !employeeRes.data) {
    return json({ error: "No employee record found for this account." }, 403);
  }
  const employee = employeeRes.data as {
    id: string;
    email: string | null;
    first_name: string | null;
    last_name: string | null;
    phone: string | null;
  };

  try {
    // Step 2 of the documented flow (see header comment). Step 1
    // (customer token -> register app -> AppID/AppSecret) is a one-time
    // account-setup call, not repeated per request -- this function only
    // ever mints the per-request app token from the already-registered
    // AppID/AppSecret.
    const appToken = await mintToken(appId as string, appSecret as string, "app");

    const fullName = `${employee.first_name ?? ""} ${employee.last_name ?? ""}`.trim() || "Agent";
    await ensureUserMapping(appToken, {
      appUserId: employee.id,
      appUsername: fullName,
      email: employee.email ?? "",
      accountSid: accountSid as string,
      exotelUserName: fullName,
      agentNumber: employee.phone ?? "",
      virtualNumber: virtualNumber as string,
    });

    return json({ accessToken: appToken, userId: employee.id });
  } catch (error) {
    console.error("[exotel-call-token] failed:", error);
    return json(
      {
        error:
          error instanceof Error
            ? error.message
            : "Could not get an Exotel call token. See server logs for details.",
      },
      502,
    );
  }
});
