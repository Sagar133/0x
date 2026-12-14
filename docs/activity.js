// "Your activity" on the Try it tab: every transaction the connected account made with the
// demo contracts, decoded into steps and state changes, plus who can move its tokens now.
//
// History comes straight from the chain: Transfer/Approval logs of tUSD and tETH that mention
// the account, then each transaction and its receipt. No indexer, no API key. Public RPCs
// answer about 5,000 blocks per log query, so the scan runs in chunks from the deploy block,
// and what has been scanned is cached in localStorage.

import {
  parseAbi, parseAbiItem, decodeEventLog, decodeFunctionData, formatUnits, maxUint256, getAddress,
} from 'https://esm.sh/viem@2.21.54';

const CHUNK = 5_000n;
// Uniswap's NonfungiblePositionManager on Sepolia: the deploy script adds liquidity through it.
const NFPM = '0x1238536071e1c677a632429e3655c799b22cda52';
const MAX_TXS = 25;

const transferEv = parseAbiItem('event Transfer(address indexed from, address indexed to, uint256 value)');
const approvalEv = parseAbiItem('event Approval(address indexed owner, address indexed spender, uint256 value)');
const swapEv = parseAbiItem('event Swap(address indexed sender, address indexed recipient, int256 amount0, int256 amount1, uint160 sqrtPriceX96, uint128 liquidity, int24 tick)');

const tokenAbi = parseAbi([
  'function faucet()',
  'function approve(address spender, uint256 amount) returns (bool)',
  'function transfer(address to, uint256 amount) returns (bool)',
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address owner, address spender) view returns (uint256)',
]);
const executeAbi = parseAbi([
  'struct Slippage { address recipient; address buyToken; uint256 minAmountOut; }',
  'function execute(Slippage slippage, bytes[] actions) payable returns (uint256)',
]);
const actionsAbi = parseAbi([
  'struct TokenPermissions { address token; uint256 amount; }',
  'struct PermitTransferFrom { TokenPermissions permitted; uint256 nonce; uint256 deadline; }',
  'function TRANSFER_FROM(address recipient, PermitTransferFrom permit, bytes sig)',
  'function UNISWAPV3(address recipient, uint256 bps, bytes path, uint256 minBuyAmount)',
  'function UNISWAPV3_VIP(address recipient, PermitTransferFrom permit, bytes path, bytes sig, uint256 minBuyAmount)',
  'function BASIC(address sellToken, uint256 bps, address target, uint256 offset, bytes data)',
]);
const permit2Abi = parseAbi([
  'function nonceBitmap(address owner, uint256 wordPos) view returns (uint256)',
  'function allowance(address owner, address token, address spender) view returns (uint160 amount, uint48 expiration, uint48 nonce)',
]);

const $ = (s) => document.querySelector(s);
const esc = (s) => String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' })[c]);
const same = (a, b) => a && b && a.toLowerCase() === b.toLowerCase();

function amt(v, dp = 6) {
  if (v === maxUint256) return 'unlimited';
  const neg = v < 0n;
  const [i, f = ''] = formatUnits(neg ? -v : v, 18).split('.');
  const fr = f.slice(0, dp).replace(/0+$/, '');
  return (neg ? '−' : '') + Number(i).toLocaleString('en-US') + (fr ? '.' + fr : '');
}
const signed = (v) => (v > 0n ? '+' : '') + amt(v);

// ---------------------------------------------------------------- context

let ctx = null; // { pub, dep, account, local, explorer, onRevoke }
let loadSeq = 0;

function names() {
  const d = ctx.dep;
  return new Map([
    [ctx.account.toLowerCase(), 'You'],
    [d.settler.toLowerCase(), 'MiniSettler'],
    [d.pool.toLowerCase(), 'Pool'],
    [d.permit2.toLowerCase(), 'Permit2'],
    [d.tUSD.toLowerCase(), 'tUSD'],
    [d.tETH.toLowerCase(), 'tETH'],
    [NFPM, 'Uniswap position manager'],
    ['0x0000000000000000000000000000000000000000', 'nobody (minted)'],
  ]);
}
function who(a) {
  const n = names().get(a.toLowerCase());
  return n ?? `${a.slice(0, 6)}…${a.slice(-4)}`;
}
function sym(token) {
  if (same(token, ctx.dep.tUSD)) return 'tUSD';
  if (same(token, ctx.dep.tETH)) return 'tETH';
  return who(token);
}
function link(kind, v, text) {
  return ctx.local ? `<span class="mono">${esc(text)}</span>`
    : `<a href="${ctx.explorer}/${kind}/${v}" target="_blank" rel="noopener">${esc(text)}</a>`;
}

export function initActivity(c) {
  ctx = c;
  $('#activity-body').hidden = false;
  $('#activity-empty').hidden = true;
  if (!ctx.local) {
    $('#activity-etherscan').innerHTML = `Reverted transactions emit no events, so they are not listed here. ${link('address', ctx.account, 'All your Sepolia transactions on Etherscan')}.`;
  }
  $('#btn-history-refresh').onclick = () => refreshActivity({ force: true });
}

export async function refreshActivity({ force = false } = {}) {
  if (!ctx) return;
  await Promise.all([renderAllowances().catch((e) => {
    $('#allowances-body').innerHTML = `<tr><td colspan="6" class="err">${esc(e.shortMessage ?? e.message)}</td></tr>`;
  }), loadHistory(force)]);
}

// ---------------------------------------------------------------- allowances panel

async function renderAllowances() {
  const { pub, dep, account } = ctx;
  const rows = [];
  for (const s of ['tUSD', 'tETH']) {
    const token = dep[s];
    const [toPermit2, toSettler, toPool, held, p2] = await Promise.all([
      pub.readContract({ address: token, abi: tokenAbi, functionName: 'allowance', args: [account, dep.permit2] }),
      pub.readContract({ address: token, abi: tokenAbi, functionName: 'allowance', args: [account, dep.settler] }),
      pub.readContract({ address: token, abi: tokenAbi, functionName: 'allowance', args: [account, dep.pool] }),
      pub.readContract({ address: token, abi: tokenAbi, functionName: 'balanceOf', args: [dep.settler] }),
      pub.readContract({ address: dep.permit2, abi: permit2Abi, functionName: 'allowance', args: [account, token, dep.settler] }),
    ]);
    const [p2amt, p2exp] = p2;
    const now = BigInt(Math.floor(Date.now() / 1000));
    const p2live = p2amt > 0n && p2exp >= now;
    rows.push(`<tr>
      <th>${s}</th>
      <td>${toPermit2 > 0n ? `<b>${amt(toPermit2)}</b> <button class="small ghost" data-revoke="${s}">Revoke</button>` : '<span class="muted">none</span>'}</td>
      <td>${toSettler > 0n ? `<b class="err">${amt(toSettler)}</b>` : '<span class="ok">none</span>'}</td>
      <td>${p2live ? `<b>${amt(BigInt(p2amt))}</b> until ${new Date(Number(p2exp) * 1000).toLocaleString()}` : '<span class="ok">none</span>'}</td>
      <td>${toPool > 0n ? amt(toPool) : '<span class="ok">none</span>'}</td>
      <td>${held > 0n ? `<b>${amt(held)}</b>` : '<span class="ok">0</span>'}</td>
    </tr>`);
  }
  $('#allowances-body').innerHTML = rows.join('');
  document.querySelectorAll('[data-revoke]').forEach((b) => { b.onclick = () => ctx.onRevoke(b.dataset.revoke); });
}

// ---------------------------------------------------------------- history: find transactions

function cacheKey() {
  return `ms-activity:${ctx.dep.chainId}:${ctx.dep.settler}:${ctx.account}`.toLowerCase();
}
function readCache() {
  try {
    const c = JSON.parse(localStorage.getItem(cacheKey()) ?? 'null');
    if (c && c.deployBlock === ctx.dep.block) return { to: BigInt(c.to), txs: c.txs };
  } catch { /* ignore */ }
  return null;
}
function writeCache(to, txs) {
  try {
    localStorage.setItem(cacheKey(), JSON.stringify({ deployBlock: ctx.dep.block, to: to.toString(), txs }));
  } catch { /* storage full or blocked: just rescan next time */ }
}

async function findTxHashes(force, onProgress) {
  const { pub, dep, account } = ctx;
  const head = await pub.getBlockNumber();
  const cached = force ? null : readCache();
  const found = new Map((cached?.txs ?? []).map((t) => [t.hash, t.block]));
  let from = cached ? cached.to + 1n : BigInt(dep.block);
  const tokens = [dep.tUSD, dep.tETH];
  const ranges = [];
  for (let b = from; b <= head; b += CHUNK) ranges.push([b, b + CHUNK - 1n > head ? head : b + CHUNK - 1n]);

  let done = 0;
  const worker = async () => {
    while (ranges.length) {
      const [fromBlock, toBlock] = ranges.shift();
      // One query per chunk: all Transfer + Approval logs of both tokens, filtered here.
      // The demo tokens see little traffic, so this is cheaper than three topic-filtered queries.
      const logs = await pub.getLogs({ address: tokens, events: [transferEv, approvalEv], fromBlock, toBlock });
      for (const l of logs) {
        const a = l.args;
        if (same(a.from, account) || same(a.to, account) || same(a.owner, account)) {
          found.set(l.transactionHash, Number(l.blockNumber));
        }
      }
      onProgress(++done, done + ranges.length);
    }
  };
  await Promise.all(Array.from({ length: 4 }, worker));
  const txs = [...found].map(([hash, block]) => ({ hash, block })).sort((a, b) => b.block - a.block);
  writeCache(head, txs);
  return txs;
}

// ---------------------------------------------------------------- history: decode one transaction

async function decodeTx(hash) {
  const { pub, dep, account } = ctx;
  const [tx, rcpt] = await Promise.all([pub.getTransaction({ hash }), pub.getTransactionReceipt({ hash })]);
  const block = await pub.getBlock({ blockNumber: rcpt.blockNumber });

  // Every token movement and approval in the receipt, in order.
  const events = [];
  for (const log of rcpt.logs) {
    const isToken = same(log.address, dep.tUSD) || same(log.address, dep.tETH);
    try {
      if (isToken) {
        const ev = decodeEventLog({ abi: [transferEv, approvalEv], data: log.data, topics: log.topics });
        events.push({ kind: ev.eventName, token: log.address, ...ev.args });
      } else if (same(log.address, dep.pool)) {
        const ev = decodeEventLog({ abi: [swapEv], data: log.data, topics: log.topics });
        events.push({ kind: 'Swap', ...ev.args });
      }
    } catch { /* an event we do not decode */ }
  }

  // Net balance change per (party, token).
  const deltas = new Map();
  const bump = (party, token, v) => {
    const k = `${party.toLowerCase()}|${token.toLowerCase()}`;
    const e = deltas.get(k) ?? { party, token, net: 0n, in: 0n, out: 0n };
    e.net += v;
    if (v > 0n) e.in += v; else e.out -= v;
    deltas.set(k, e);
  };
  for (const e of events) {
    if (e.kind !== 'Transfer') continue;
    bump(e.from, e.token, -e.value);
    bump(e.to, e.token, e.value);
  }

  const d = {
    hash, tx, rcpt, time: Number(block.timestamp) * 1000, events, deltas: [...deltas.values()],
    ok: rcpt.status === 'success', fee: rcpt.gasUsed * (rcpt.effectiveGasPrice ?? 0n),
  };

  // What kind of transaction is it? Smart accounts (EIP-7702, e.g. MetaMask's) send a call
  // *through* another contract, so tx.to is not the contract that was really called. The real
  // call is still inside the calldata, and the events show what happened, so use those.
  const demo = [dep.settler, dep.tUSD, dep.tETH, NFPM];
  d.via = tx.to && !demo.some((a) => same(a, tx.to)) ? tx.to : null;
  d.tokenCalled = tx.to;
  const exec = same(tx.to, dep.settler) ? tryDecode(tx.input, executeAbi) : findEmbedded(tx.input, EXECUTE_SELECTOR, executeAbi);
  const mintedToMe = events.find((e) => e.kind === 'Transfer' && /^0x0{40}$/i.test(e.from) && same(e.to, account));
  const myApproval = events.find((e) => e.kind === 'Approval' && same(e.owner, account));

  if (!tx.to) {
    d.type = 'deploy';
    d.created = rcpt.contractAddress;
  } else if (same(tx.to, NFPM)) {
    d.type = 'liquidity';
  } else if (exec || events.some((e) => e.kind === 'Swap')) {
    d.type = 'swap';
    if (exec) await decodeSwap(d, exec.args);
  } else if (!d.via) {
    try {
      const { functionName, args } = decodeFunctionData({ abi: tokenAbi, data: tx.input });
      d.type = functionName;
      d.callArgs = args;
    } catch { d.type = 'other'; }
  } else if (mintedToMe && events.filter((e) => e.kind === 'Transfer').length === 1) {
    d.type = 'faucet';
  } else if (myApproval && !events.some((e) => e.kind === 'Transfer')) {
    d.type = 'approve';
    d.callArgs = [myApproval.spender, myApproval.value];
    d.tokenCalled = myApproval.token;
  } else {
    d.type = 'other';
  }
  if (d.via) d.viaSelector = tx.input.slice(0, 10);
  return d;
}

const EXECUTE_SELECTOR = '93ef7e1c'; // execute((address,address,uint256),bytes[])

function tryDecode(data, abi) {
  try { return decodeFunctionData({ abi, data }); } catch { return null; }
}

/// Finds a call to `selector` embedded anywhere in `input` (an ABI-encoded `bytes` inside a
/// wrapper call) and decodes it. ABI offsets are relative to the selector, so decoding from
/// there works even with the wrapper's data after it.
function findEmbedded(input, selector, abi) {
  const hex = input.slice(2).toLowerCase();
  for (let i = hex.indexOf(selector); i !== -1; i = hex.indexOf(selector, i + 1)) {
    if (i % 2) continue; // must start on a byte boundary
    const r = tryDecode(`0x${hex.slice(i)}`, abi);
    if (r) return r;
  }
  return null;
}

async function decodeSwap(d, args) {
  const { pub, dep, account } = ctx;
  d.slippage = args[0];
  d.actions = args[1].map((a) => tryDecode(a, actionsAbi) ?? { functionName: `unknown ${a.slice(0, 10)}` });
  const withPermit = d.actions.find((a) => a.functionName === 'UNISWAPV3_VIP' || a.functionName === 'TRANSFER_FROM');
  if (withPermit) {
    d.permit = withPermit.args[1];
    const word = d.permit.nonce >> 8n;
    const bit = d.permit.nonce & 255n;
    const bitmap = await pub.readContract({ address: dep.permit2, abi: permit2Abi, functionName: 'nonceBitmap', args: [account, word] });
    d.nonce = { word, bit, used: ((bitmap >> bit) & 1n) === 1n };
  }
}


// ---------------------------------------------------------------- history: describe

function narrate(e) {
  const dep = ctx.dep;
  if (e.kind === 'Swap') {
    return `<b>Pool swap event</b>: the pool records the trade and its new price (tick ${e.tick}).`;
  }
  const s = sym(e.token);
  if (e.kind === 'Approval') {
    const what = e.value === 0n ? 'removed' : `set to ${amt(e.value)} ${s}`;
    return `<b>Approval</b>: ${who(e.owner)} → ${who(e.spender)}: allowance ${what}.`;
  }
  const line = `<b>${amt(e.value)} ${s}</b>: ${who(e.from)} → ${who(e.to)}`;
  const from = e.from.toLowerCase();
  const to = e.to.toLowerCase();
  const settler = dep.settler.toLowerCase();
  const pool = dep.pool.toLowerCase();
  const me = ctx.account.toLowerCase();
  if (from === '0x0000000000000000000000000000000000000000') return `${line}. The faucet mints new test tokens to you.`;
  if (from === pool && to === settler) return `${line}. The pool sends the output first, before it has been paid (UniswapV3 is optimistic).`;
  if (from === pool && to === me) return `${line}. The pool pays you directly (the last hop's recipient is you).`;
  if (from === me && to === pool) return `${line}. Inside the pool's callback, MiniSettler asks Permit2 to move your tokens straight from your wallet to the pool. They never pass through MiniSettler.`;
  if (from === settler && to === me) return `${line}. <code>_settle</code> checks MiniSettler's balance against your minimum, then sends you all of it.`;
  if (from === settler && to === pool) return `${line}. MiniSettler pays the pool from its own balance (a later hop or split).`;
  if (from === me && to === settler) return `${line}. Permit2 pulls your tokens into MiniSettler (TRANSFER_FROM).`;
  return `${line}.`;
}

function summary(d) {
  const me = ctx.account;
  const mine = d.deltas.filter((x) => same(x.party, me) && x.net !== 0n);
  const sold = mine.filter((x) => x.net < 0n).map((x) => `${amt(-x.net)} ${sym(x.token)}`);
  const got = mine.filter((x) => x.net > 0n).map((x) => `${amt(x.net)} ${sym(x.token)}`);
  switch (d.type) {
    case 'swap': return { badge: 'Swap', text: `${sold.join(', ') || '?'} → ${got.join(', ') || '?'}` };
    case 'faucet': return { badge: 'Faucet', text: `+${got.join(', ')}` };
    case 'approve': {
      const [spender, value] = d.callArgs;
      const s = sym(d.tokenCalled);
      if (value === 0n) return { badge: 'Revoke', text: `${who(spender)} can no longer spend your ${s}` };
      return { badge: 'Approve', text: `${who(spender)} may spend ${amt(value)} ${s}` };
    }
    case 'deploy': return { badge: 'Deploy', text: `Created ${who(d.created)}${got.length ? `, minted ${got.join(', ')} to you` : ''}` };
    case 'liquidity': return { badge: 'Liquidity', text: `Added ${sold.join(' + ')} to the pool` };
    case 'transfer': return { badge: 'Transfer', text: `${sold.join(', ')} → ${who(d.callArgs[0])}` };
    default: return { badge: 'Other', text: [...sold.map((x) => `−${x}`), ...got.map((x) => `+${x}`)].join(', ') || 'token event' };
  }
}

function explainType(d) {
  if (d.type === 'deploy') return 'You deployed this contract (the deploy script). A test token mints its initial supply to the deployer.';
  if (d.type === 'liquidity') return 'The deploy script added full-range liquidity to the tUSD/tETH pool through Uniswap\'s position manager. You own the position as an NFT; these tokens are what every swap trades against.';
  if (d.type === 'faucet') return 'You called <code>faucet()</code> on the test token, which mints tokens to the caller. No other contract is involved.';
  if (d.type === 'approve') {
    const [spender, value] = d.callArgs;
    if (same(spender, ctx.dep.permit2)) {
      return value === 0n
        ? 'You removed Permit2\'s allowance. Until you approve again, no Permit2 signature can move this token.'
        : 'The one-time setup for this token: Permit2 may move it, but only when you also sign a message for a specific spender, amount and deadline. MiniSettler itself gets no allowance.';
    }
    return `You approved ${esc(who(spender))} directly.`;
  }
  if (d.type === 'swap') {
    return 'One <code>execute</code> call. You never approved MiniSettler: it spent your Permit2 signature once, inside the pool\'s callback.';
  }
  return 'A transaction that moved demo tokens in or out of your wallet.';
}

function renderTx(d) {
  const s = summary(d);
  const when = new Date(d.time);
  const parts = [];
  parts.push(`<p>${explainType(d)}</p>`);
  if (d.via) {
    const how = d.viaSelector === '0xcef6d209' ? ' with <code>redeemDelegations</code>' : '';
    parts.push(`<p class="note small">Sent through your smart account: your wallet is an EIP-7702 delegated account, so it called ${link('address', d.via, who(d.via))}${how}, which made the call above on your account's behalf. That is also why Permit2 checks your signatures with ERC-1271.</p>`);
  }

  if (d.type === 'swap' && d.actions) {
    const path = d.actions.find((a) => a.functionName?.startsWith('UNISWAPV3'))?.args?.[2];
    const hops = [];
    if (path) {
      for (let i = 2; i + 86 <= path.length; i += 46) { // hex: token 40 + fee 6 + token 40
        hops.push(`${sym(getAddress('0x' + path.slice(i, i + 40)))} → ${sym(getAddress('0x' + path.slice(i + 46, i + 86)))} (fee ${parseInt(path.slice(i + 40, i + 46), 16) / 10_000}%)`);
      }
    }
    parts.push(`<h4>What you asked for</h4><ul>
      <li>Actions: ${d.actions.map((a) => `<code>${esc(a.functionName)}</code>`).join(', ')}</li>
      ${hops.length ? `<li>Route: ${hops.join(', then ')}</li>` : ''}
      ${d.slippage && d.slippage.buyToken !== '0x0000000000000000000000000000000000000000'
        ? `<li>Minimum out: ${amt(d.slippage.minAmountOut)} ${sym(d.slippage.buyToken)}, checked by <code>_settle</code> on MiniSettler's own balance</li>` : ''}
      ${d.permit ? `<li>Permit2 signature: up to ${amt(d.permit.permitted.amount)} ${sym(d.permit.permitted.token)}, spender MiniSettler, valid until ${new Date(Number(d.permit.deadline) * 1000).toLocaleTimeString()}</li>` : ''}
    </ul>`);
  }

  if (d.events.length) {
    parts.push(`<h4>What happened, in order</h4><ol class="tx-steps">${d.events.map((e) => `<li>${narrate(e)}</li>`).join('')}</ol>`);
  }

  const rows = d.deltas
    .filter((x) => x.in !== 0n || x.out !== 0n)
    .sort((a, b) => (same(a.party, ctx.account) ? -1 : 0) - (same(b.party, ctx.account) ? -1 : 0))
    .map((x) => {
      const passThrough = x.net === 0n && x.in > 0n;
      return `<tr><td>${esc(who(x.party))}</td><td>${sym(x.token)}</td>
        <td class="num ${x.net > 0n ? 'ok' : x.net < 0n ? 'neg' : ''}">${x.net === 0n ? '0' : signed(x.net)}</td>
        <td class="muted small">${passThrough ? `in ${amt(x.in)} and straight out again: holds nothing after` : ''}</td></tr>`;
    });
  if (rows.length) {
    parts.push(`<h4>Balance changes</h4><div class="table-wrap"><table class="data compact"><thead><tr><th>Account</th><th>Token</th><th class="num">Change</th><th></th></tr></thead><tbody>${rows.join('')}</tbody></table></div>`);
  }

  const approvals = d.events.filter((e) => e.kind === 'Approval');
  const state = [];
  for (const e of approvals) {
    const owner = who(e.owner);
    state.push(`<li>${owner === 'You' ? 'Your' : `${esc(owner)}'s`} ${sym(e.token)} allowance for ${who(e.spender)}: <b>${e.value === 0n ? 'none' : amt(e.value)}</b></li>`);
  }
  if (d.nonce) {
    state.push(`<li>Permit2 nonce word ${d.nonce.word.toString().slice(0, 12)}${d.nonce.word.toString().length > 12 ? '…' : ''}, bit ${d.nonce.bit}: <b>${d.nonce.used ? 'used' : 'unused'}</b>. ${d.nonce.used ? 'Replaying this signature now reverts with <code>InvalidNonce()</code>.' : ''}</li>`);
  }
  if (d.type === 'swap') {
    state.push('<li>Your allowance for MiniSettler: <b>none</b> before and after. Permit2 spent your ERC-20 approval to it, which stays the same if it is unlimited.</li>');
    state.push('<li>MiniSettler\'s transient slots (payer, expected callback) were set during the call and are empty again afterwards.</li>');
  }
  if (state.length) parts.push(`<h4>State left behind</h4><ul>${state.join('')}</ul>`);

  parts.push(`<p class="muted small">Block ${d.rcpt.blockNumber} · gas used ${Number(d.rcpt.gasUsed).toLocaleString('en-US')} · fee ${amt(d.fee, 8)} ETH · ${link('tx', d.hash, `${d.hash.slice(0, 10)}…${d.hash.slice(-6)}`)}</p>`);

  return `<details class="tx${d.ok ? '' : ' failed'}">
    <summary>
      <span class="badge b-${s.badge.toLowerCase()}">${s.badge}</span>
      <span class="tx-text">${esc(s.text)}</span>
      <span class="tx-time muted" title="${when.toLocaleString()}">${when.toLocaleString(undefined, { month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit' })}</span>
    </summary>
    <div class="tx-body">${parts.join('')}</div>
  </details>`;
}

// ---------------------------------------------------------------- history: load

async function loadHistory(force) {
  const seq = ++loadSeq;
  const box = $('#history');
  const status = $('#history-status');
  status.textContent = 'Scanning the chain for your transactions…';
  try {
    const txs = await findTxHashes(force, (done, total) => {
      if (seq === loadSeq) status.textContent = `Scanning blocks… ${done}/${total}`;
    });
    if (seq !== loadSeq) return;
    if (!txs.length) {
      status.textContent = '';
      box.innerHTML = '<p class="muted">No transactions with the demo tokens yet. Use a faucet button to start.</p>';
      return;
    }
    status.textContent = `Loading ${Math.min(txs.length, MAX_TXS)} transaction${txs.length === 1 ? '' : 's'}…`;
    const decoded = await Promise.all(txs.slice(0, MAX_TXS).map((t) => decodeTx(t.hash).catch((e) => ({ error: e, hash: t.hash }))));
    if (seq !== loadSeq) return;
    const failed = (hash, e) => `<p class="err small">Could not show ${esc(hash.slice(0, 10))}…: ${esc(e.shortMessage ?? e.message)}</p>`;
    box.innerHTML = decoded.map((d) => {
      if (d.error) return failed(d.hash, d.error);
      try { return renderTx(d); } catch (e) { console.error(e); return failed(d.hash, e); }
    }).join('');
    status.textContent = txs.length > MAX_TXS ? `Showing your latest ${MAX_TXS} of ${txs.length}.` : `${txs.length} transaction${txs.length === 1 ? '' : 's'}, newest first.`;
  } catch (e) {
    console.error(e);
    if (seq !== loadSeq) return;
    status.textContent = '';
    box.innerHTML = `<p class="err">Could not read your history: ${esc(e.shortMessage ?? e.message)}</p>`;
  }
}
