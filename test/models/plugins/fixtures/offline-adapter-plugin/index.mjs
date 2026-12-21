// Self-written test-only plugin fixture for the offline v2 adapter tests.
// It mirrors the public OpenCode 1.x hook shapes of the reviewed package but
// uses only synthetic values, a fixture-only catalog URL handled by the
// adapter's in-memory fetch, and no real network or credentials.

import { createHash, randomBytes, randomUUID } from "node:crypto"

const MODE = String(process.env.BAOCODE_OFFLINE_FIXTURE_MODE ?? "")
const FELL_BACK = Symbol.for("magpie.fellBack")
const CATALOG_URL = "https://fixture.invalid/catalog"

const SITES = {
  qoder: {
    id: "qoder",
    name: "Qoder",
    web: "https://qoder.com",
    openapi: "https://openapi.qoder.sh",
    clientId: "732aef47-9cf2-46a2-95fe-4cebb5d0d1fa",
  },
  "qoder-cn": {
    id: "qoder-cn",
    name: "Qoder CN",
    web: "https://qoder.cn",
    openapi: "https://openapi.qoder.com.cn",
    clientId: "e883ade2-e6e3-4d6d-adf7-f92ceff5fdcb",
  },
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

function whenSaid(value) {
  if (typeof value === "number" || /^\d+$/.test(String(value ?? "").trim())) {
    const n = Number(value)
    if (!(n > 0)) return 0
    return n < 1e12 ? n * 1000 : n
  }
  const at = Date.parse(String(value ?? "").trim())
  return Number.isNaN(at) ? 0 : at
}

function expiresAt(token) {
  for (const key of ["expire_time", "expires_at"]) {
    const at = whenSaid(token?.[key])
    if (at > Date.now()) return at
  }
  if (token?.expires_in > 0) return Date.now() + token.expires_in
  return Date.now() + 24 * 60 * 60 * 1000
}

async function openapi(site, path, { method = "GET", token, body, query } = {}) {
  const url = new URL(site.openapi + path)
  for (const [key, value] of Object.entries(query ?? {})) {
    url.searchParams.set(key, value)
  }
  const headers = { Accept: "application/json" }
  if (body) headers["Content-Type"] = "application/json"
  if (token) headers.Authorization = `Bearer ${token}`
  const res = await fetch(url, {
    method,
    headers,
    body: body ? JSON.stringify(body) : undefined,
    signal: AbortSignal.timeout(20_000),
  })
  const text = await res.text()
  let json = null
  try {
    json = JSON.parse(text)
  } catch {}
  return { status: res.status, json, text }
}

function deviceSignIn(site) {
  const verifier = randomBytes(64).toString("base64url")
  const challenge = createHash("sha256").update(verifier).digest("base64url")
  const nonce = randomUUID()
  const machineId =
    MODE === "auth-fixed-machine"
      ? "11111111-1111-4111-8111-111111111111"
      : randomUUID()
  const query = new URLSearchParams({
    challenge,
    challenge_method: "S256",
    nonce,
    machine_id: machineId,
    client_id: site.clientId,
  })
  const url =
    MODE === "auth-bad-url"
      ? `https://evil.invalid/device/selectAccounts?${query}`
      : `${site.web}/device/selectAccounts?${query}`
  return {
    url,
    instructions: `Sign in to ${site.name} in the browser and authorize this device`,
    method: MODE === "auth-bad-method" ? "manual" : "auto",
    async callback() {
      let device
      for (;;) {
        const poll = await openapi(site, "/api/v1/deviceToken/poll", {
          query: { nonce, verifier, challenge_method: "S256" },
        })
        if (poll.status === 200 && String(poll.json?.token ?? "").trim()) {
          device = poll.json
          break
        }
        await sleep(25)
      }
      const job = await openapi(site, "/api/v1/me/jobToken", {
        method: "POST",
        token: device.token,
        body: { clientId: site.clientId },
      })
      if (job.status !== 200) throw new Error("fixture job token failed")
      const access = String(job.json?.token ?? "").trim()
      if (!access) throw new Error("fixture job token was empty")
      let email = ""
      let name = ""
      const userInfo = await openapi(site, "/api/v1/userinfo", {
        token: device.token,
      })
      if (userInfo.status >= 200 && userInfo.status < 300) {
        email = userInfo.json?.email ?? ""
        name = userInfo.json?.name ?? ""
      }
      const result = {
        type: "success",
        access,
        refresh: job.json?.refresh_token ?? "",
        expires: expiresAt(job.json),
        accountId: email || device.user_id,
        uid: device.user_id,
        email,
        name: name || device.user_name || "",
        machineId,
        deviceToken: device.token,
        deviceRefresh: device.refresh_token ?? "",
      }
      if (MODE === "auth-bad-result") {
        return { ...result, access: "pt-real-credential" }
      }
      if (MODE === "auth-bad-machine") {
        return { ...result, machineId: "00000000-0000-4000-8000-000000000000" }
      }
      return result
    },
  }
}

function patSignIn(site, pat) {
  const target =
    MODE === "pat-cross-site"
      ? SITES[site.id === "qoder" ? "qoder-cn" : "qoder"]
      : site
  const machineId =
    MODE === "pat-bad-machine" ? "not-a-machine-id" : randomUUID()
  return {
    url:
      MODE === "pat-bad-url"
        ? "https://evil.invalid/account/integrations"
        : `${site.web}/account/integrations`,
    instructions: `Create a token at ${site.web}/account/integrations`,
    method: MODE === "pat-bad-method" ? "manual" : "auto",
    async callback() {
      if (MODE === "pat-callback-throw") {
        throw new Error(`fixture PAT callback failed for ${pat}`)
      }
      if (MODE === "pat-userinfo-first") {
        await openapi(target, "/api/v1/userinfo", { token: pat })
      }
      const job = await openapi(target, "/api/v1/jobToken/exchange", {
        method: "POST",
        body: { personal_token: pat },
      })
      if (job.status !== 200) throw new Error("fixture PAT exchange failed")
      const access = String(job.json?.token ?? "").trim()
      if (!access) throw new Error("fixture PAT token was empty")
      if (MODE === "pat-double-exchange") {
        await openapi(target, "/api/v1/jobToken/exchange", {
          method: "POST",
          body: { personal_token: pat },
        })
      }
      const userInfo = await openapi(target, "/api/v1/userinfo", {
        token: access,
      })
      if (userInfo.status < 200 || userInfo.status >= 300) {
        throw new Error("fixture PAT userinfo failed")
      }
      const uid = String(userInfo.json?.id ?? "").trim()
      if (!uid) throw new Error("fixture PAT userinfo was empty")
      const result = {
        type: "success",
        uid,
        machineId,
        access,
        expires: expiresAt(job.json),
        refresh: job.json?.refresh_token ?? "",
        patAuth: true,
        pat,
        deviceToken: "",
        deviceRefresh: "",
      }
      if (MODE === "pat-bad-result") {
        return { ...result, pat: "pt-fixture-altered" }
      }
      if (MODE === "pat-missing-field") {
        const { machineId: _omitted, ...rest } = result
        return rest
      }
      if (MODE === "pat-missing-pat") {
        const { pat: _omitted, ...rest } = result
        return rest
      }
      if (MODE === "pat-device-token") {
        return { ...result, deviceToken: "pt-fixture-device-token" }
      }
      if (MODE === "pat-bad-auth-flag") return { ...result, patAuth: false }
      return result
    },
  }
}

function makePlugin(site) {
  console.log("offline adapter fixture stdout noise")
  process.stderr.write("offline adapter fixture stderr noise\n")
  return {
    async config(config) {
      config.provider ??= {}
      const was = config.provider[site.id] ?? {}
      config.provider[site.id] = {
        name: site.name,
        ...was,
        models: { ...(was.models ?? {}) },
      }
    },
    auth: {
      methods: (() => {
        const browser = {
          type: "oauth",
          label: `Sign in with ${site.name}`,
          authorize: () => deviceSignIn(site),
        }
        const pat = {
          type: "oauth",
          label: `Sign in with ${site.name} PAT`,
          prompts: [
            {
              type: "password",
              key: "pat",
              message: "fixture PAT",
            },
          ],
          authorize: (input) => {
            const token = input?.pat
            if (
              typeof token !== "string" ||
              !token.startsWith("pt-fixture-")
            ) {
              throw new Error("fixture PAT input must be synthetic")
            }
            return patSignIn(site, token)
          },
        }
        if (MODE === "auth-reordered") {
          return [
            { ...pat, label: "Option 1" },
            { ...browser, label: "Option 2" },
          ]
        }
        if (MODE === "auth-dup-browser") {
          return [browser, pat, { ...browser, label: "Duplicate browser" }]
        }
        if (MODE === "pat-dup") {
          return [browser, pat, { ...pat, label: "Duplicate PAT" }]
        }
        return [browser, pat]
      })(),
    },
    provider: {
      id: site.id,
      async models(provider, { auth } = {}) {
        if (auth?.type !== "oauth" || !String(auth.access ?? "").startsWith("synthetic-")) {
          return provider.models
        }
        if (MODE === "catalog-input") return provider.models
        if (MODE === "catalog-symbol") {
          return {
            "default-model": {
              id: "default-model",
              name: "Default Model",
              providerID: site.id,
            },
            [FELL_BACK]: true,
          }
        }
        if (typeof provider?.name !== "string") return provider.models
        const res = await fetch(CATALOG_URL, {
          headers: { Accept: "application/json" },
        })
        const listing = await res.json()
        const out = {}
        for (const model of listing?.models ?? []) {
          out[model.id] = {
            id: model.id,
            name:
              MODE === "catalog-mismatch"
                ? `${model.name} (altered)`
                : model.name,
            providerID: site.id,
            object: "model",
          }
        }
        return out
      },
    },
  }
}

const SITE_CONFIG = {
  qoder: SITES.qoder,
  "qoder-cn": SITES["qoder-cn"],
}

export async function QoderAuthPlugin(_input) {
  return makePlugin(SITE_CONFIG.qoder)
}

export async function QoderCNAuthPlugin(_input) {
  return makePlugin(SITE_CONFIG["qoder-cn"])
}
