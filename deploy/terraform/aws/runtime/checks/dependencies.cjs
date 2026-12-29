const dns = require("node:dns/promises");
const https = require("node:https");
const { Client } = require("pg");
const { createClient } = require("redis");
const { connect, credsAuthenticator } = require("nats");
const { KMSClient, DecryptCommand } = require("@aws-sdk/client-kms");
const { S3Client, ListObjectsV2Command } = require("@aws-sdk/client-s3");

const results = [];
const config = { region: process.env.AWS_REGION, maxAttempts: 2 };
const kms = new KMSClient(config);
const s3 = new S3Client(config);
const timeout = setTimeout(() => {
  console.error("Dependency validation exceeded its time limit");
  process.exit(1);
}, 240000);

async function check(name, fn) {
  try {
    const detail = await fn();
    results.push({ name, ok: true, ...detail });
    console.log(JSON.stringify(results.at(-1)));
  } catch (error) {
    // Only reasons this script wrote itself are logged; a client error may carry connection details.
    results.push({ name, ok: false, ...(error?.reason ? { reason: error.reason } : {}) });
    console.error(JSON.stringify(results.at(-1)));
  }
}

function failure(reason) {
  return Object.assign(new Error(reason), { reason });
}

async function withDatabase(connectionString, fn) {
  const client = new Client({ connectionString, connectionTimeoutMillis: 10000, query_timeout: 20000 });
  client.on("error", () => {});
  try {
    await client.connect();
    await client.query("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY");
    await client.query("SET LOCAL statement_timeout = '15s'");
    return await fn(client);
  } finally {
    await client.end().catch(() => {});
  }
}

function requestJSON(url, headers = {}) {
  return new Promise((resolve, reject) => {
    const req = https.get(url, { headers, timeout: 15000 }, (res) => {
      let body = "";
      res.on("data", (chunk) => { body += chunk; });
      res.on("end", () => {
        if (res.statusCode !== 200) return reject(new Error("Unexpected response"));
        try { resolve(JSON.parse(body)); } catch { reject(new Error("Unexpected JSON")); }
      });
    });
    req.on("timeout", () => req.destroy());
    req.on("error", reject);
  });
}

async function main() {
  await check("planetscale_private_dns", async () => {
    const host = new URL(process.env.PRIMARY_DB).hostname;
    const addresses = await dns.resolve4(host);
    if (!addresses.length || addresses.some((ip) => !ip.startsWith("10."))) throw new Error("Private DNS required");
    return { private_addresses: addresses.length };
  });

  for (const [name, variable] of [["backend_database", "PRIMARY_DB"], ["consumer_database", "CONSUMER_DB"], ["realtime_database", "REALTIME_DB"]]) {
    await check(name, () => withDatabase(process.env[variable], async (db) => {
      const out = await db.query("SELECT count(*)::int AS readable_tables FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname='public' AND c.relkind='r' AND has_table_privilege(c.oid,'SELECT')");
      const version = await db.query("SELECT version,dirty FROM schema_migrations");
      if (!out.rows[0].readable_tables || version.rows.some((r) => r.dirty)) throw new Error("Database validation failed");
      return { readable_tables: out.rows[0].readable_tables, migration_clean: true };
    }));
  }

  await check("stored_credentials_and_kms", () => withDatabase(process.env.PRIMARY_DB, (db) => verifyStoredCredentials(db, kms, DecryptCommand, process.env)));

  await check("existing_shared_cache", async () => {
    const client = createClient({ url: process.env.REDIS, socket: { connectTimeout: 10000, reconnectStrategy: false } });
    client.on("error", () => {});
    try { await client.connect(); if (await client.ping() !== "PONG") throw new Error("Cache check failed"); }
    finally { client.destroy(); }
    return {};
  });
  await check("private_valkey", async () => {
    const client = createClient({ password: process.env.NEW_REDIS_PASSWORD, socket: { host: process.env.CACHE_HOST, port: 6379, tls: true, servername: process.env.CACHE_HOST, rejectUnauthorized: true, connectTimeout: 10000, reconnectStrategy: false } });
    client.on("error", () => {});
    try { await client.connect(); if (await client.ping() !== "PONG") throw new Error("Cache check failed"); }
    finally { client.destroy(); }
    return { tls_verified: true };
  });
  // The hosted deployment runs NATS with JSON only; it no longer reads Kafka or Avro.
  if (process.env.EVENTBUS_PROVIDER !== "nats" || process.env.CODEC_PROVIDER !== "json") throw new Error("The AWS deployment requires EVENTBUS_PROVIDER=nats and CODEC_PROVIDER=json");
  if (["EVENTBUS_READ_BOTH", "CODEC_READ_BOTH", "EVENTBUS_HOLD_READS"].some((name) => !["", "0", "false", undefined].includes(process.env[name]))) throw new Error("The AWS deployment no longer reads a second bus or codec");
  await check("private_nats", async () => {
    const nc = await connect({
      servers: process.env.NATS_URL.split(","),
      authenticator: credsAuthenticator(Buffer.from(process.env.NATS_CREDS_B64, "base64")),
      tls: process.env.NATS_TLS_CA_B64 ? { ca: Buffer.from(process.env.NATS_TLS_CA_B64, "base64").toString("utf8") } : {},
      maxReconnectAttempts: 0, timeout: 10000,
    }).catch(() => { throw failure("connect"); });
    try {
      const manager = await nc.jetstreamManager();
      const expected = Number(process.env.NATS_REPLICAS || "3");
      // A follower on a busy stream is briefly behind the leader, so lag only fails once it outlasts ~30s.
      for (let attempt = 1; ; attempt++) {
        const info = await manager.streams.info(process.env.NATS_STREAM_NAME || "warmbly").catch(() => { throw failure("stream_info"); });
        const replicas = info.cluster?.replicas || [];
        if (info.config.num_replicas !== expected || replicas.length !== expected - 1) throw failure("replica_count");
        if (replicas.every((replica) => replica.current)) return { tls_verified: true, replicas: expected, read_only: true, attempts: attempt };
        if (attempt === 7) throw failure(`replicas_not_current:${replicas.filter((replica) => !replica.current).map((replica) => replica.name).join("+")}`);
        await new Promise((resolve) => setTimeout(resolve, 5000));
      }
    } finally { await nc.close(); }
  });
  await check("blob_bucket_as_task_role", async () => {
    await s3.send(new ListObjectsV2Command({ Bucket: process.env.BLOB_BUCKET, MaxKeys: 1 }));
    return {};
  });
  kms.destroy();
  s3.destroy();
  clearTimeout(timeout);
  console.log(JSON.stringify({ checks: results.length, passed: results.filter((r) => r.ok).length, production_writes: false }));
  process.exit(results.every((r) => r.ok) ? 0 : 1);
}

main().catch(() => { console.error("Dependency validation failed; credential values omitted"); process.exit(1); });
