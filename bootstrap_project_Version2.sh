#!/usr/bin/env bash
set -euo pipefail

echo "== Diamond Rewards bootstrap: creating project tree =="

# create directories
mkdir -p infra/migrations
mkdir -p server/src
mkdir -p worker/src
mkdir -p client/src

################################################################################
# infra/.env.example
################################################################################
cat > infra/.env.example <<'EOF'
# Copy to .env and fill securely (DO NOT COMMIT .env to git)

# Postgres (for local dev only; use managed DB in production)
POSTGRES_USER=diamond
POSTGRES_PASSWORD=diamond_password
POSTGRES_DB=diamond_db
POSTGRES_PORT=5432

# App / Server
NODE_ENV=development
PORT=4000
# JWT secret (generate random >=32 bytes)
JWT_SECRET=replace-with-long-random-secret
# ENCRYPTION_KEY_BASE64: 32-bytes key base64 encoded for AES-256-GCM
ENCRYPTION_KEY_BASE64=BASE64_ENCODED_32_BYTE_KEY_HERE

# Redis
REDIS_URL=redis://redis:6379

# Rate limits & lockout
WITHDRAW_MAX_PER_HOUR=5
MAX_FAILED_LOGIN=5
LOCK_WINDOW_SEC=900

# ALLOWED_ORIGINS (comma-separated) - leave empty for dev only
ALLOWED_ORIGINS=
EOF

################################################################################
# infra/migrations/initial_schema.sql
################################################################################
cat > infra/migrations/initial_schema.sql <<'EOF'
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

CREATE TABLE users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text UNIQUE NOT NULL,
  password_hash text NOT NULL,
  created_at timestamptz DEFAULT now()
);

CREATE TABLE balances (
  user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  amount_bigint bigint NOT NULL DEFAULT 0
);

CREATE TABLE withdrawals (
  id text PRIMARY KEY,
  user_id uuid REFERENCES users(id),
  amount bigint NOT NULL,
  bank_name text NOT NULL,
  bank_info_encrypted bytea NOT NULL,
  bank_info_iv bytea NOT NULL,
  bank_info_tag bytea NOT NULL,
  status text NOT NULL DEFAULT 'PENDING',
  created_at timestamptz DEFAULT now(),
  updated_at timestamptz DEFAULT now()
);

CREATE TABLE idempotency_keys (
  key text PRIMARY KEY,
  user_id uuid NOT NULL,
  created_at timestamptz DEFAULT now(),
  response jsonb
);

CREATE TABLE audit_logs (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid,
  action text NOT NULL,
  meta jsonb,
  created_at timestamptz DEFAULT now()
);
EOF

################################################################################
# infra/docker-compose.yml
################################################################################
cat > infra/docker-compose.yml <<'EOF'
version: '3.8'
services:
  postgres:
    image: postgres:15-alpine
    environment:
      POSTGRES_USER: ${POSTGRES_USER:-diamond}
      POSTGRES_PASSWORD: ${POSTGRES_PASSWORD:-diamond_password}
      POSTGRES_DB: ${POSTGRES_DB:-diamond_db}
    ports: ["5432:5432"]
    volumes:
      - pgdata:/var/lib/postgresql/data
      - ./migrations:/docker-entrypoint-initdb.d:ro

  redis:
    image: redis:7-alpine
    ports: ["6379:6379"]

  server:
    build:
      context: ../server
      dockerfile: Dockerfile
    env_file:
      - ../infra/.env
    depends_on:
      - postgres
      - redis
    ports:
      - "4000:4000"
    restart: unless-stopped
    working_dir: /app

  worker:
    build:
      context: ../worker
      dockerfile: Dockerfile
    env_file:
      - ../infra/.env
    depends_on:
      - postgres
      - redis
    restart: unless-stopped
    working_dir: /app

  client:
    build:
      context: ../client
      dockerfile: Dockerfile
    env_file:
      - ../infra/.env
    ports:
      - "5173:5173"
    restart: unless-stopped
    working_dir: /app

volumes:
  pgdata:
EOF

################################################################################
# server Dockerfile & package
################################################################################
cat > server/Dockerfile <<'EOF'
FROM node:18-alpine
WORKDIR /app
COPY package.json package-lock.json* ./
RUN npm ci --production || true
COPY . .
ENV NODE_ENV=production
EXPOSE 4000
CMD ["node", "src/index.js"]
EOF

cat > server/package.json <<'EOF'
{
  "name": "diamond-server",
  "version": "1.0.0",
  "main": "src/index.js",
  "scripts": {
    "start": "node src/index.js",
    "dev": "nodemon src/index.js"
  },
  "dependencies": {
    "bcrypt": "^5.1.0",
    "bull": "^3.29.3",
    "cors": "^2.8.5",
    "dotenv": "^16.0.3",
    "express": "^4.18.2",
    "express-rate-limit": "^6.7.0",
    "helmet": "^6.0.1",
    "ioredis": "^5.3.2",
    "joi": "^17.8.3",
    "jsonwebtoken": "^9.0.0",
    "morgan": "^1.10.0",
    "pg": "^8.10.0",
    "uuid": "^9.0.0"
  }
}
EOF

################################################################################
# server src files
################################################################################
cat > server/src/index.js <<'EOF'
require('dotenv').config();
const express = require('express');
const helmet = require('helmet');
const rateLimit = require('express-rate-limit');
const cors = require('cors');
const morgan = require('morgan');
const withdrawRoutes = require('./routes/withdraw');
const authRoutes = require('./routes/auth');
const { initDB } = require('./db');

const app = express();

// SECURITY: disable x-powered-by
app.disable('x-powered-by');

app.use(helmet({ contentSecurityPolicy: false, referrerPolicy: { policy: 'no-referrer' } }));
app.use(helmet.hsts({ maxAge: 63072000, includeSubDomains: true, preload: true }));

const allowedOrigins = (process.env.ALLOWED_ORIGINS || '').split(',').map(s => s.trim()).filter(Boolean);
app.use(cors({
  origin: function(origin, callback){
    if (!origin) return callback(null, true);
    if (allowedOrigins.length === 0) return callback(null, true);
    if (allowedOrigins.indexOf(origin) !== -1) return callback(null, true);
    return callback(new Error('CORS not allowed'), false);
  },
  optionsSuccessStatus: 200
}));

app.use(express.json({ limit: '10kb' }));
app.use(morgan('combined'));

const globalLimiter = rateLimit({ windowMs: 60 * 1000, max: 200 });
app.use(globalLimiter);

app.use('/api/auth', authRoutes);
app.use('/api/withdraw', withdrawRoutes);

app.use((err, req, res, next) => {
  console.error('Unhandled error:', err && err.stack ? err.stack : err);
  if (res.headersSent) return next(err);
  res.status(500).json({ error: 'server_error' });
});

const PORT = process.env.PORT || 4000;
initDB().then(() => {
  app.listen(PORT, () => {
    console.log(`Server listening on ${PORT}`);
  });
}).catch(err => {
  console.error('DB init failed', err);
  process.exit(1);
});
EOF

cat > server/src/db.js <<'EOF'
const { Pool } = require('pg');

const connectionString = process.env.DATABASE_URL ||
  `postgres://${process.env.POSTGRES_USER}:${process.env.POSTGRES_PASSWORD}@postgres:5432/${process.env.POSTGRES_DB}`;

const pool = new Pool({ connectionString });

async function initDB() {
  await pool.query('SELECT 1');
}

module.exports = { pool, initDB };
EOF

cat > server/src/utils/crypto.js <<'EOF'
const crypto = require('crypto');

const keyBase64 = process.env.ENCRYPTION_KEY_BASE64;
if (!keyBase64) throw new Error('ENCRYPTION_KEY_BASE64 not set');
const KEY = Buffer.from(keyBase64, 'base64');
if (KEY.length !== 32) throw new Error('ENCRYPTION_KEY_BASE64 must decode to 32 bytes');

function encryptJSON(obj) {
  const iv = crypto.randomBytes(12);
  const cipher = crypto.createCipheriv('aes-256-gcm', KEY, iv);
  const plaintext = Buffer.from(JSON.stringify(obj), 'utf8');
  const ciphertext = Buffer.concat([cipher.update(plaintext), cipher.final()]);
  const tag = cipher.getAuthTag();
  return { ciphertext, iv, tag };
}

function decryptToJSON({ ciphertext, iv, tag }) {
  const decipher = crypto.createDecipheriv('aes-256-gcm', KEY, iv);
  decipher.setAuthTag(tag);
  const plain = Buffer.concat([decipher.update(ciphertext), decipher.final()]);
  return JSON.parse(plain.toString('utf8'));
}

module.exports = { encryptJSON, decryptToJSON };
EOF

cat > server/src/utils/authBrute.js <<'EOF'
const Redis = require('ioredis');
const redis = new Redis(process.env.REDIS_URL || 'redis://redis:6379');

const MAX_FAILED = Number(process.env.MAX_FAILED_LOGIN || 5);
const LOCK_WINDOW = Number(process.env.LOCK_WINDOW_SEC || 15 * 60);

async function recordFailedLogin(userId) {
  if (!userId) return;
  const key = `fail:${userId}`;
  const v = await redis.incr(key);
  if (v === 1) {
    await redis.expire(key, LOCK_WINDOW);
  }
  return Number(v);
}

async function getFailedAttempts(userId) {
  if (!userId) return 0;
  const key = `fail:${userId}`;
  const v = await redis.get(key);
  return Number(v || 0);
}

async function resetFailed(userId) {
  if (!userId) return;
  await redis.del(`fail:${userId}`);
}

module.exports = { recordFailedLogin, getFailedAttempts, resetFailed, MAX_FAILED, LOCK_WINDOW };
EOF

cat > server/src/middleware/auth.js <<'EOF'
const jwt = require('jsonwebtoken');
const { pool } = require('../db');

module.exports = async function authMiddleware(req, res, next) {
  try {
    const auth = req.headers.authorization;
    if (!auth || !auth.startsWith('Bearer ')) return res.status(401).json({ error: 'unauth' });
    const token = auth.split(' ')[1];
    const payload = jwt.verify(token, process.env.JWT_SECRET);
    const { rows } = await pool.query('SELECT id, email FROM users WHERE id=$1', [payload.sub]);
    if (!rows[0]) return res.status(401).json({ error: 'user_not_found' });
    req.user = rows[0];
    next();
  } catch (err) {
    return res.status(401).json({ error: 'invalid_token' });
  }
};
EOF

cat > server/src/routes/auth.js <<'EOF'
const express = require('express');
const router = express.Router();
const bcrypt = require('bcrypt');
const jwt = require('jsonwebtoken');
const { pool } = require('../db');
const { recordFailedLogin, getFailedAttempts, resetFailed, MAX_FAILED, LOCK_WINDOW } = require('../utils/authBrute');

// Register (demo only) - in prod enforce email verification
router.post('/register', async (req, res) => {
  const { email, password } = req.body;
  if (!email || !password) return res.status(400).json({ error: 'missing' });
  if (typeof password !== 'string' || password.length < 8) return res.status(400).json({ error: 'weak_password' });
  const hash = await bcrypt.hash(password, 10);
  try {
    const r = await pool.query('INSERT INTO users(email, password_hash) VALUES($1,$2) RETURNING id, email', [email, hash]);
    const user = r.rows[0];
    await pool.query('INSERT INTO balances(user_id, amount_bigint) VALUES($1,$2)', [user.id, 0]);
    const token = jwt.sign({ sub: user.id, email: user.email }, process.env.JWT_SECRET, { expiresIn: '7d' });
    res.json({ token });
  } catch (err) {
    console.error('register error', err);
    res.status(500).json({ error: 'server_error' });
  }
});

// Login with brute-force protection
router.post('/login', async (req, res) => {
  const { email, password } = req.body;
  if (!email || !password) return res.status(400).json({ error: 'missing' });
  try {
    const r = await pool.query('SELECT id, password_hash FROM users WHERE email=$1', [email]);
    if (!r.rowCount) return res.status(401).json({ error: 'invalid' });
    const user = r.rows[0];

    const failedCount = await getFailedAttempts(user.id);
    if (failedCount >= MAX_FAILED) return res.status(429).json({ error: 'account_locked', retryAfterSec: LOCK_WINDOW });

    const ok = await bcrypt.compare(password, user.password_hash);
    if (!ok) {
      await recordFailedLogin(user.id);
      return res.status(401).json({ error: 'invalid' });
    }

    await resetFailed(user.id);
    const token = jwt.sign({ sub: user.id }, process.env.JWT_SECRET, { expiresIn: '7d' });
    res.json({ token });
  } catch (err) {
    console.error('login error', err);
    res.status(500).json({ error: 'server_error' });
  }
});

module.exports = router;
EOF

cat > server/src/queue.js <<'EOF'
const Queue = require('bull');

const withdrawQueue = new Queue('withdraw', process.env.REDIS_URL || 'redis://redis:6379');

withdrawQueue.on('error', (err) => console.error('WithdrawQueue error', err));
withdrawQueue.on('failed', (job, err) => console.warn('Withdraw job failed', job.id, err));
withdrawQueue.on('completed', (job) => console.log('Withdraw job completed', job.id));

module.exports = withdrawQueue;
EOF

cat > server/src/routes/withdraw.js <<'EOF'
const express = require('express');
const router = express.Router();
const Joi = require('joi');
const { pool } = require('../db');
const auth = require('../middleware/auth');
const { encryptJSON } = require('../utils/crypto');
const rateLimit = require('express-rate-limit');
const withdrawQueue = require('../queue');

const schema = Joi.object({
  amount: Joi.number().integer().min(10000).max(10000000).required(),
  bankName: Joi.string().max(200).required(),
  bankNum: Joi.string().pattern(/^\d{6,20}$/).required(),
  bankHolder: Joi.string().min(2).max(200).required()
});

// Withdraw rate limiter - per-user
const withdrawLimiter = rateLimit({
  windowMs: 60 * 60 * 1000,
  max: Number(process.env.WITHDRAW_MAX_PER_HOUR || 5),
  message: { error: 'too_many_withdrawals' },
  keyGenerator: function (req) {
    if (req.user && req.user.id) return `user_${req.user.id}`;
    return req.ip;
  }
});

router.post('/', auth, withdrawLimiter, async (req, res) => {
  const idempotencyKey = req.headers['idempotency-key'];
  if (!idempotencyKey) return res.status(400).json({ error: 'idempotency_key_required' });

  const { error, value } = schema.validate(req.body);
  if (error) return res.status(400).json({ error: 'invalid_payload', details: error.details });

  const client = await pool.connect();
  try {
    await client.query('BEGIN');

    const ik = await client.query('SELECT response FROM idempotency_keys WHERE key=$1 FOR UPDATE', [idempotencyKey]);
    if (ik.rowCount > 0) {
      const row = ik.rows[0];
      if (row.response) {
        await client.query('COMMIT');
        return res.status(200).json({ idempotent: true, ...row.response });
      } else {
        await client.query('ROLLBACK');
        return res.status(409).json({ error: 'idempotency_in_progress' });
      }
    }

    await client.query('INSERT INTO idempotency_keys(key, user_id) VALUES($1,$2)', [idempotencyKey, req.user.id]);

    const bq = await client.query('SELECT amount_bigint FROM balances WHERE user_id=$1 FOR UPDATE', [req.user.id]);
    const balance = bq.rowCount ? Number(bq.rows[0].amount_bigint) : 0;
    if (value.amount > balance) {
      const resp = { error: 'insufficient_funds' };
      await client.query('UPDATE idempotency_keys SET response=$1 WHERE key=$2', [resp, idempotencyKey]);
      await client.query('ROLLBACK');
      return res.status(400).json(resp);
    }

    const withdrawalId = 'WD_' + Date.now().toString(36).toUpperCase();
    const enc = encryptJSON({ bankNum: value.bankNum, bankHolder: value.bankHolder });
    await client.query(
      `INSERT INTO withdrawals(id, user_id, amount, bank_name, bank_info_encrypted, bank_info_iv, bank_info_tag, status)
       VALUES($1,$2,$3,$4,$5,$6,$7,$8)`,
      [withdrawalId, req.user.id, value.amount, value.bankName, enc.ciphertext, enc.iv, enc.tag, 'PENDING']
    );

    await client.query('UPDATE balances SET amount_bigint = amount_bigint - $1 WHERE user_id=$2', [value.amount, req.user.id]);
    await client.query('INSERT INTO audit_logs(user_id, action, meta) VALUES($1,$2,$3)', [req.user.id, 'withdraw_requested', { withdrawalId, amount: value.amount }]);

    await client.query('COMMIT');

    const response = { success: true, withdrawalId, status: 'PENDING' };
    await pool.query('UPDATE idempotency_keys SET response=$1 WHERE key=$2', [response, idempotencyKey]);

    // Enqueue job for worker
    try {
      await withdrawQueue.add({ withdrawalId }, {
        attempts: 5,
        backoff: { type: 'exponential', delay: 2000 },
        removeOnComplete: true,
        removeOnFail: false
      });
    } catch (qErr) {
      console.error('Failed to enqueue withdraw job', qErr);
    }

    return res.json(response);
  } catch (err) {
    await client.query('ROLLBACK');
    console.error('withdraw error', err);
    return res.status(500).json({ error: 'server_error' });
  } finally {
    client.release();
  }
});

module.exports = router;
EOF

################################################################################
# worker files
################################################################################
cat > worker/Dockerfile <<'EOF'
FROM node:18-alpine
WORKDIR /app
COPY package.json package-lock.json* ./
RUN npm ci --production || true
COPY . .
CMD ["node", "src/worker.js"]
EOF

cat > worker/package.json <<'EOF'
{
  "name": "diamond-worker",
  "version": "1.0.0",
  "main": "src/worker.js",
  "dependencies": {
    "bull": "^3.29.3",
    "pg": "^8.10.0",
    "dotenv": "^16.0.3"
  }
}
EOF

cat > worker/src/worker.js <<'EOF'
require('dotenv').config();
const Queue = require('bull');
const { Pool } = require('pg');
const { decryptToJSON } = require('../../server/src/utils/crypto');

const pool = new Pool({ connectionString: process.env.DATABASE_URL || `postgres://${process.env.POSTGRES_USER}:${process.env.POSTGRES_PASSWORD}@postgres:5432/${process.env.POSTGRES_DB}` });
const withdrawQueue = new Queue('withdraw', process.env.REDIS_URL || 'redis://redis:6379');

withdrawQueue.process(async (job, done) => {
  const { withdrawalId } = job.data;
  try {
    const r = await pool.query('SELECT * FROM withdrawals WHERE id=$1 FOR UPDATE', [withdrawalId]);
    if (!r.rowCount) return done(new Error('withdrawal not found'));
    const w = r.rows[0];
    if (w.status !== 'PENDING') {
      console.log('Withdrawal already processed or in-progress:', withdrawalId, w.status);
      return done();
    }
    const bankInfo = decryptToJSON({ ciphertext: w.bank_info_encrypted, iv: w.bank_info_iv, tag: w.bank_info_tag });

    await pool.query('UPDATE withdrawals SET status=$1, updated_at=now() WHERE id=$2', ['PROCESSING', withdrawalId]);

    # simulate transfer
    await new Promise(r => setTimeout(r, 2000));

    await pool.query('UPDATE withdrawals SET status=$1, updated_at=now() WHERE id=$2', ['PAID', withdrawalId]);
    await pool.query('INSERT INTO audit_logs(user_id, action, meta) VALUES($1,$2,$3)', [w.user_id, 'withdraw_paid', { withdrawalId }]);

    done();
  } catch (err) {
    console.error('worker error', err);
    done(err);
  }
});

console.log('Worker started, waiting for jobs...');
EOF

################################################################################
# client files
################################################################################
cat > client/Dockerfile <<'EOF'
FROM node:18-alpine
WORKDIR /app
COPY package.json package-lock.json* ./
RUN npm ci || true
COPY . .
EXPOSE 5173
CMD ["npm", "run", "dev"]
EOF

cat > client/package.json <<'EOF'
{
  "name": "diamond-client",
  "version": "1.0.0",
  "private": true,
  "scripts": {
    "dev": "vite",
    "build": "vite build",
    "preview": "vite preview"
  },
  "dependencies": {
    "react": "^18.2.0",
    "react-dom": "^18.2.0"
  },
  "devDependencies": {
    "vite": "^4.0.0"
  }
}
EOF

cat > client/src/main.jsx <<'EOF'
import React from 'react';
import { createRoot } from 'react-dom/client';
import App from './App';
import './styles.css';

createRoot(document.getElementById('root')).render(<App />);
EOF

cat > client/src/App.jsx <<'EOF'
import React, { useState } from 'react';

export default function App(){
  const [token, setToken] = useState('');
  const [email, setEmail] = useState('');
  const [password, setPassword] = useState('');
  const [amount, setAmount] = useState(10000);
  const [bankName, setBankName] = useState('MB Bank (Quân Đội)');
  const [bankNum, setBankNum] = useState('0987654321');
  const [bankHolder, setBankHolder] = useState('NGUYEN VAN A');
  const [msg, setMsg] = useState('');

  async function register(){
    try {
      const res = await fetch('/api/auth/register', { method:'POST', headers:{'Content-Type':'application/json'}, body: JSON.stringify({ email, password }) });
      const j = await res.json();
      if (j.token){ setToken(j.token); setMsg('Registered & token received'); }
      else setMsg(JSON.stringify(j));
    } catch (err) { setMsg('Network error'); }
  }

  async function withdraw(){
    if (!token) { setMsg('Login/register first'); return; }
    const idempotencyKey = cryptoRandomId();
    try {
      const res = await fetch('/api/withdraw', {
        method: 'POST',
        headers: { 'Content-Type': 'application/json', 'Authorization': 'Bearer '+token, 'Idempotency-Key': idempotencyKey },
        body: JSON.stringify({ amount: Number(amount), bankName, bankNum, bankHolder })
      });
      const j = await res.json();
      setMsg(JSON.stringify(j));
    } catch (err) { setMsg('Network error'); }
  }

  function cryptoRandomId(){
    return 'id-' + Math.random().toString(36).slice(2) + Date.now().toString(36);
  }

  return (
    <div style={{ padding: 20, color:'#fff', background:'#071028', minHeight:'100vh', fontFamily:'Arial' }}>
      <h2>Diamond Rewards — Demo</h2>

      <div style={{ marginBottom: 18 }}>
        <h4>Register</h4>
        <input placeholder="email" value={email} onChange={e=>setEmail(e.target.value)} style={{ marginRight:8 }} />
        <input placeholder="password" type="password" value={password} onChange={e=>setPassword(e.target.value)} style={{ marginRight:8 }} />
        <button onClick={register}>Register</button>
      </div>

      <div style={{ marginBottom: 18 }}>
        <h4>Withdraw</h4>
        <div style={{ marginBottom:6 }}>
          <label>Amount: </label>
          <input value={amount} onChange={e=>setAmount(e.target.value)} style={{ width:120 }} />
        </div>
        <div style={{ marginBottom:6 }}>
          <label>Bank: </label>
          <input value={bankName} onChange={e=>setBankName(e.target.value)} style={{ width:220 }} />
        </div>
        <div style={{ marginBottom:6 }}>
          <label>Bank Num: </label>
          <input value={bankNum} onChange={e=>setBankNum(e.target.value)} style={{ width:160 }} />
        </div>
        <div style={{ marginBottom:6 }}>
          <label>Holder: </label>
          <input value={bankHolder} onChange={e=>setBankHolder(e.target.value)} style={{ width:220 }} />
        </div>
        <button onClick={withdraw}>Withdraw</button>
      </div>

      <div>
        <h4>Output</h4>
        <pre style={{ background:'#001025', padding:12 }}>{msg}</pre>
      </div>
    </div>
  );
}
EOF

cat > client/src/styles.css <<'EOF'
html,body,#root { height:100%; margin:0; font-family:Inter, system-ui, -apple-system, 'Segoe UI', Roboto, 'Helvetica Neue', Arial; }
input { padding:6px 8px; border-radius:6px; border:1px solid #2b3b4b; background:#081425; color:#fff; }
button { padding:6px 10px; border-radius:6px; border:none; background:#0ea5a4; color:#042; cursor:pointer; }
EOF

################################################################################
# README + .gitignore
################################################################################
cat > README.md <<'EOF'
# Diamond Rewards — Full-stack Secure Template

This repository contains a demo full-stack system:
- React frontend (client/)
- Node.js Express API (server/)
- Worker (worker/) for background processing (Bull/Redis)
- Postgres for persistence and Redis for queue
- Docker Compose for local development

Security features implemented:
- Server-side validation (Joi)
- Parameterized DB queries (pg)
- Idempotency key handling for state-changing operations
- AES-256-GCM encryption for sensitive bank info (server-side)
- Rate-limiting and helmet headers
- Worker separated from API to process payments asynchronously
- Audit logs for critical actions

Quick start (development)
1. Copy infra/.env.example -> infra/.env and fill values:
   - Generate ENCRYPTION_KEY_BASE64:
     - Linux/Mac: `head -c 32 /dev/urandom | base64`
     - Paste the base64 into ENCRYPTION_KEY_BASE64
   - Set JWT_SECRET to a long random secret (>=32 bytes recommended)
2. From infra/ directory run:
   docker-compose up --build
3. Access client: http://localhost:5173
   API: http://localhost:4000

Important production notes
- DO NOT commit .env or secrets into git.
- Use a secrets manager (AWS Secrets Manager/HashiCorp Vault) for ENCRYPTION_KEY and JWT_SECRET.
- Use TLS (HTTPS) via reverse proxy or managed LB.
- Restrict CORS to your domain.
- Enforce KYC & 2FA for high-value withdrawals.
- Integrate a real payment gateway in worker with secure credentials.
- Run periodic security scans and regular backups.
EOF

cat > .gitignore <<'EOF'
node_modules/
.env
infra/.env
.DS_Store
dist/
.vscode/
EOF

echo
echo "== Bootstrap finished =="
echo "Next steps:"
echo "1) Copy infra/.env.example -> infra/.env and fill secrets (ENCRYPTION_KEY_BASE64, JWT_SECRET, POSTGRES_*, REDIS_URL)."
echo "   Generate ENCRYPTION_KEY_BASE64: head -c 32 /dev/urandom | base64"
echo "   Generate JWT_SECRET: node -e \"console.log(require('crypto').randomBytes(48).toString('hex'))\""
echo "2) From infra/: docker-compose up --build"
echo "3) Or run server locally: cd server && npm ci && export $(cat ../infra/.env | xargs) && node src/index.js"
echo
echo "DO NOT commit infra/.env. Use a secrets manager in production."