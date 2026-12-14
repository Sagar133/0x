// MiniSettler demo UI. Plain ES modules, no build step, so it can be served by GitHub Pages.
//
// The swap here does exactly what test/MiniSettler.sepolia.t.sol does:
//   1. sign a Permit2 PermitTransferFrom (spender = settler)
//   2. execute(Slippage(taker, buyToken, minOut), [UNISWAPV3_VIP(settler, permit, path, sig, 0)])
//
// `?local` runs against an anvil fork on 127.0.0.1:8545 with anvil's unlocked dev account,
// so the whole flow can be tested without a browser wallet (see script/local-demo.sh).

import {
  createPublicClient, createWalletClient, custom, http, fallback, parseAbi, encodeFunctionData,
  encodePacked, parseUnits, formatUnits, maxUint256, BaseError, ContractFunctionRevertedError,
} from 'https://esm.sh/viem@2.21.54';
import { sepolia } from 'https://esm.sh/viem@2.21.54/chains';
import { initActivity, refreshActivity } from './activity.js';

const LOCAL = new URLSearchParams(location.search).has('local');
const LOCAL_RPC = 'http://127.0.0.1:8545';
const LOCAL_ACCOUNT = '0xf39Fd6e51aad88F6F4ce6aB8827279cffFb92266'; // anvil dev account 0
const EXPLORER = 'https://sepolia.etherscan.io';
const PERMIT_TTL = 30 * 60; // seconds

const erc20Abi = parseAbi([
  'function balanceOf(address) view returns (uint256)',
  'function allowance(address,address) view returns (uint256)',
  'function approve(address,uint256) returns (bool)',
  'function faucet()',
  'error InsufficientBalance()',
  'error InsufficientAllowance()',
]);

// Settler + Permit2 errors, so reverts show a name instead of hex.
const settlerAbi = parseAbi([
  'struct Slippage { address recipient; address buyToken; uint256 minAmountOut; }',
  'function execute(Slippage slippage, bytes[] actions) payable returns (uint256)',
  'error ReentrantExecute()',
  'error ActionInvalid(uint256 i, bytes4 action)',
  'error PermitOnlyFirst(uint256 i)',
  'error InvalidCallback()',
  'error CallbackNotSpent(address target)',
  'error ConfusedDeputy(address target)',
  'error InvalidPath()',
  'error InvalidOffset()',
  'error InvalidTarget(address target)',
  'error TokenMismatch(address permitToken, address pathToken)',
  'error TooMuchSlippage(address token, uint256 expected, uint256 actual)',
  'error AmountTooLarge(uint256 amount)',
  'error InvalidNonce()',
  'error SignatureExpired(uint256 deadline)',
  'error InvalidSigner()',
  'error InvalidSignature()',
  'error InvalidAmount(uint256 maxAmount)',
  'error InsufficientBalance()',
  'error InsufficientAllowance()',
]);

const actionsAbi = parseAbi([
  'struct TokenPermissions { address token; uint256 amount; }',
  'struct PermitTransferFrom { TokenPermissions permitted; uint256 nonce; uint256 deadline; }',
  'function UNISWAPV3_VIP(address recipient, PermitTransferFrom permit, bytes path, bytes sig, uint256 minBuyAmount)',
]);

const quoterAbi = parseAbi([
  'struct QuoteExactInputSingleParams { address tokenIn; address tokenOut; uint256 amountIn; uint24 fee; uint160 sqrtPriceLimitX96; }',
  'function quoteExactInputSingle(QuoteExactInputSingleParams params) returns (uint256 amountOut, uint160, uint32, uint256)',
]);

const permitTypes = {
  PermitTransferFrom: [
    { name: 'permitted', type: 'TokenPermissions' },
    { name: 'spender', type: 'address' },
    { name: 'nonce', type: 'uint256' },
    { name: 'deadline', type: 'uint256' },
  ],
  TokenPermissions: [
    { name: 'token', type: 'address' },
    { name: 'amount', type: 'uint256' },
  ],
};

// ------------------------------------------------------------------------------- state

const $ = (s) => document.querySelector(s);
const state = { dep: null, pub: null, wallet: null, account: null, quote: null, busy: false };
const chain = LOCAL ? { ...sepolia, rpcUrls: { default: { http: [LOCAL_RPC] } } } : sepolia;

const sellSym = () => $('#sell').value;
const buySym = () => (sellSym() === 'tUSD' ? 'tETH' : 'tUSD');
const addr = (sym) => state.dep[sym];

function toast(msg) {
  const t = $('#toast');
  t.textContent = msg;
  t.classList.add('show');
  clearTimeout(toast.t);
  toast.t = setTimeout(() => t.classList.remove('show'), 3500);
}

function fmt(v, dp = 4) {
  const [i, f = ''] = formatUnits(v, 18).split('.');
  const fr = f.slice(0, dp).replace(/0+$/, '');
  return Number(i).toLocaleString('en-US') + (fr ? '.' + fr : '');
}

function txLink(hash) {
  return LOCAL ? `<span class="mono">${hash.slice(0, 10)}…</span>`
    : `<a href="${EXPLORER}/tx/${hash}" target="_blank" rel="noopener">${hash.slice(0, 10)}…</a>`;
}

function explain(e) {
  if (e instanceof BaseError) {
    const rev = e.walk((x) => x instanceof ContractFunctionRevertedError);
    if (rev?.data?.errorName) {
      const args = (rev.data.args ?? []).map((a) => (typeof a === 'bigint' ? a.toString() : a)).join(', ');
      return `${rev.data.errorName}(${args})`;
    }
    return e.shortMessage;
  }
  return e?.message ?? String(e);
}

// ------------------------------------------------------------------------------- progress log

const progress = {
  reset() { $('#progress').innerHTML = ''; },
  step(text) {
    const li = document.createElement('li');
    li.innerHTML = text + ' …';
    $('#progress').appendChild(li);
    return {
      ok(extra = '') { li.innerHTML = `${text} ${extra}`; li.className = 'ok'; },
      fail(err) { li.textContent = `${text}: ${err}`; li.className = 'err'; },
    };
  },
};

// ------------------------------------------------------------------------------- setup

async function loadDeployment() {
  const file = LOCAL ? 'deployments/local.json' : 'deployments/sepolia.json';
  const res = await fetch(file, { cache: 'no-store' });
  if (!res.ok) throw new Error(`No ${file}. Run the deploy script first.`);
  return res.json();
}

function renderContracts() {
  const d = state.dep;
  const rows = [
    ['MiniSettler', d.settler], ['tUSD', d.tUSD], ['tETH', d.tETH],
    ['Pool (0.3%)', d.pool], ['Permit2', d.permit2], ['QuoterV2', d.quoter],
  ];
  $('#contracts').innerHTML = rows.map(([k, a]) =>
    `<dt>${k}</dt><dd>${LOCAL ? a : `<a href="${EXPLORER}/address/${a}" target="_blank" rel="noopener">${a}</a>`}</dd>`
  ).join('');
}

// ------------------------------------------------------------------------------- wallets
//
// EIP-6963: every installed wallet announces its own provider, so the page talks to the one
// you pick. Relying on the shared `window.ethereum` breaks when several wallet extensions are
// installed: they overwrite or proxy it, and the proxy's "which wallet?" prompt can fail.

const wallets = new Map(); // uuid -> { info, provider }

window.addEventListener('eip6963:announceProvider', (e) => {
  const { info, provider } = e.detail ?? {};
  if (!info?.uuid || !provider?.request || wallets.has(info.uuid)) return;
  wallets.set(info.uuid, { info, provider });
  if (!$('#wallet-picker').hidden) renderPicker();
});
window.dispatchEvent(new Event('eip6963:requestProvider'));

const SEPOLIA_HEX = '0xaa36a7';

function walletError(e) {
  const code = e?.code ?? e?.data?.originalError?.code;
  if (code === 4001) return 'You rejected the request in your wallet.';
  if (code === -32002) return 'Your wallet already has a request open. Open the extension to answer it.';
  const msg = e?.shortMessage ?? e?.message ?? 'Wallet error';
  return `${msg}. Try another wallet from the list, or turn off other wallet extensions.`;
}

function renderPicker() {
  const box = $('#wallet-picker');
  box.innerHTML = '';
  for (const { info, provider } of wallets.values()) {
    const b = document.createElement('button');
    b.className = 'wallet';
    if (typeof info.icon === 'string' && info.icon.startsWith('data:image/')) {
      const img = document.createElement('img');
      img.src = info.icon;
      img.alt = '';
      b.appendChild(img);
    }
    b.appendChild(document.createTextNode(info.name ?? 'Wallet'));
    b.onclick = () => connectWith(provider).catch((e) => toast(walletError(e)));
    box.appendChild(b);
  }
  box.hidden = false;
}

async function ensureSepolia(provider) {
  if ((await provider.request({ method: 'eth_chainId' })) === SEPOLIA_HEX) return;
  try {
    await provider.request({ method: 'wallet_switchEthereumChain', params: [{ chainId: SEPOLIA_HEX }] });
  } catch (e) {
    const code = e?.code ?? e?.data?.originalError?.code;
    if (code !== 4902) throw e;
    // The wallet does not know Sepolia yet: add it, which also switches to it.
    await provider.request({
      method: 'wallet_addEthereumChain',
      params: [{
        chainId: SEPOLIA_HEX,
        chainName: 'Sepolia',
        nativeCurrency: { name: 'Sepolia Ether', symbol: 'ETH', decimals: 18 },
        rpcUrls: ['https://ethereum-sepolia-rpc.publicnode.com'],
        blockExplorerUrls: [EXPLORER],
      }],
    });
  }
}

async function connect() {
  if (LOCAL) return connected(LOCAL_ACCOUNT, createWalletClient({ account: LOCAL_ACCOUNT, chain, transport: http(LOCAL_RPC) }));
  if (wallets.size === 1) return connectWith([...wallets.values()][0].provider);
  if (wallets.size > 1) { renderPicker(); toast('Pick a wallet'); return; }
  // Older wallets that do not support EIP-6963.
  if (window.ethereum?.request) return connectWith(window.ethereum);
  toast('No browser wallet found. Install MetaMask or another EVM wallet.');
}

async function connectWith(provider) {
  const [account] = await provider.request({ method: 'eth_requestAccounts' });
  if (!account) throw new Error('The wallet returned no account.');
  await ensureSepolia(provider);
  provider.on?.('accountsChanged', () => location.reload());
  provider.on?.('chainChanged', () => location.reload());
  $('#wallet-picker').hidden = true;
  return connected(account, createWalletClient({ account, chain, transport: custom(provider) }));
}

async function connected(account, wallet) {
  state.account = account;
  state.wallet = wallet;
  $('#account').textContent = state.account;
  $('#btn-connect').textContent = 'Connected';
  $('#btn-connect').disabled = true;

  const code = await state.pub.getCode({ address: state.account });
  if (code && code !== '0x') {
    $('#connect-hint').textContent =
      'This account has code (an EIP-7702 delegation or a smart account). Permit2 will verify your signature with ERC-1271 through that code, which works only if it supports it.';
  }
  initActivity({
    pub: state.pub, dep: state.dep, account: state.account, local: LOCAL, explorer: EXPLORER,
    onRevoke: (sym) => {
      progress.reset();
      return guarded(() => send(`Revoke Permit2's ${sym} allowance`, {
        address: addr(sym), abi: erc20Abi, functionName: 'approve', args: [state.dep.permit2, 0n],
      }));
    },
  });
  await refresh();
}

async function refresh() {
  if (!state.account) return;
  for (const sym of ['tUSD', 'tETH']) {
    const [bal, allowance] = await Promise.all([
      state.pub.readContract({ address: addr(sym), abi: erc20Abi, functionName: 'balanceOf', args: [state.account] }),
      state.pub.readContract({ address: addr(sym), abi: erc20Abi, functionName: 'allowance', args: [state.account, state.dep.permit2] }),
    ]);
    const row = document.querySelector(`tr[data-token="${sym}"]`);
    row.querySelector('.bal').textContent = fmt(bal);
    row.querySelector('.appr').innerHTML = allowance > 0n ? '<span class="yes">yes</span>' : 'no';
    state[sym] = { bal, allowance };
  }
  // History and allowances load in the background; they must not hold up the buttons.
  refreshActivity().catch(console.error);
  await updateQuote();
}

// ------------------------------------------------------------------------------- quote

function parseAmount() {
  try {
    const v = parseUnits($('#amount').value.trim() || '0', 18);
    return v > 0n ? v : null;
  } catch { return null; }
}

function minOut(quote) {
  const pct = Number($('#slippage').value);
  const bps = BigInt(Math.round((Number.isFinite(pct) ? Math.min(Math.max(pct, 0), 50) : 1) * 100));
  return quote * (10_000n - bps) / 10_000n;
}

let quoteSeq = 0;
async function updateQuote() {
  const seq = ++quoteSeq;
  $('#buy').textContent = buySym();
  const amount = parseAmount();
  state.quote = null;
  $('#quote').textContent = '–';
  $('#min-out').textContent = '';
  if (amount) {
    try {
      const { result } = await state.pub.simulateContract({
        address: state.dep.quoter, abi: quoterAbi, functionName: 'quoteExactInputSingle',
        args: [{ tokenIn: addr(sellSym()), tokenOut: addr(buySym()), amountIn: amount, fee: state.dep.fee, sqrtPriceLimitX96: 0n }],
      });
      if (seq !== quoteSeq) return;
      state.quote = result[0];
      $('#quote').textContent = fmt(state.quote, 6);
      $('#min-out').textContent = `min ${fmt(minOut(state.quote), 6)} ${buySym()}`;
    } catch (e) {
      if (seq !== quoteSeq) return;
      $('#quote').textContent = 'no quote';
    }
  }
  updateButtons();
}

function updateButtons() {
  const s = state[sellSym()];
  const amount = parseAmount();
  const ready = state.account && s && amount && !state.busy;
  $('#btn-approve').disabled = !(ready && s.allowance < amount);
  $('#btn-swap').disabled = !(ready && state.quote && s.allowance >= amount && s.bal >= amount);
  $('#btn-swap').title = s && amount && s.bal < amount ? 'Not enough balance: use the faucet' : '';
}

// ------------------------------------------------------------------------------- actions

async function send(label, request) {
  const p = progress.step(label);
  try {
    const { request: req } = await state.pub.simulateContract({ account: state.account, ...request });
    const hash = await state.wallet.writeContract(req);
    const rcpt = await state.pub.waitForTransactionReceipt({ hash });
    if (rcpt.status !== 'success') throw new Error('transaction reverted');
    p.ok(txLink(hash));
    return rcpt;
  } catch (e) {
    p.fail(explain(e));
    throw e;
  }
}

async function guarded(fn) {
  if (state.busy) return;
  state.busy = true;
  updateButtons();
  try { await fn(); } catch (e) { console.error(e); } finally {
    state.busy = false;
    await refresh().catch(console.error);
  }
}

async function faucet(sym) {
  progress.reset();
  await guarded(() => send(`Faucet ${sym}`, { address: addr(sym), abi: erc20Abi, functionName: 'faucet' }));
}

async function approve() {
  progress.reset();
  const sym = sellSym();
  await guarded(() => send(`Approve Permit2 to spend ${sym}`, {
    address: addr(sym), abi: erc20Abi, functionName: 'approve', args: [state.dep.permit2, maxUint256],
  }));
}

function randomNonce() {
  // Permit2 nonces are an unordered bitmap: any unused uint256 works.
  const b = crypto.getRandomValues(new Uint8Array(32));
  return BigInt('0x' + [...b].map((x) => x.toString(16).padStart(2, '0')).join(''));
}

async function swap() {
  progress.reset();
  await guarded(async () => {
    const d = state.dep;
    const sell = addr(sellSym());
    const buy = addr(buySym());
    const amount = parseAmount();
    const min = minOut(state.quote);
    const block = await state.pub.getBlock();
    const permit = {
      permitted: { token: sell, amount },
      nonce: randomNonce(),
      deadline: block.timestamp + BigInt(PERMIT_TTL),
    };

    const ps = progress.step('Sign Permit2 message (free, no transaction)');
    let sig;
    try {
      sig = await state.wallet.signTypedData({
        account: state.account,
        domain: { name: 'Permit2', chainId: chain.id, verifyingContract: d.permit2 },
        types: permitTypes,
        primaryType: 'PermitTransferFrom',
        message: { ...permit, spender: d.settler },
      });
      ps.ok('<span class="mono">' + sig.slice(0, 12) + '…</span>');
    } catch (e) { ps.fail(explain(e)); throw e; }

    const path = encodePacked(['address', 'uint24', 'address'], [sell, d.fee, buy]);
    // Output goes to the settler; `_settle` checks it against `min` and forwards it to you.
    const action = encodeFunctionData({
      abi: actionsAbi, functionName: 'UNISWAPV3_VIP', args: [d.settler, permit, path, sig, 0n],
    });
    const slippage = { recipient: state.account, buyToken: buy, minAmountOut: min };
    $('#calldata').textContent =
      `execute(\n  slippage = { recipient: ${slippage.recipient}, buyToken: ${buy} (${buySym()}), minAmountOut: ${min} },\n` +
      `  actions  = [\n    ${action}\n  ]\n)\n\npath = ${path}\n       ${sellSym()} | fee ${d.fee} | ${buySym()}`;

    const before = state[buySym()].bal;
    await send(`execute: ${fmt(amount)} ${sellSym()} → ${buySym()}`, {
      address: d.settler, abi: settlerAbi, functionName: 'execute', args: [slippage, [action]],
    });
    const after = await state.pub.readContract({ address: buy, abi: erc20Abi, functionName: 'balanceOf', args: [state.account] });
    progress.step(`Received ${fmt(after - before, 6)} ${buySym()}`).ok();
  });
}

// ------------------------------------------------------------------------------- wire up

async function main() {
  if (LOCAL) {
    $('#network-tag').textContent = 'Local fork';
    $('#network-tag').classList.add('local');
    $('#connect-hint').textContent = `Local mode: anvil at ${LOCAL_RPC}, using anvil's unlocked dev account. No wallet needed.`;
    $('#btn-connect').textContent = 'Use dev account';
  }
  try {
    state.dep = await loadDeployment();
  } catch (e) {
    $('#connect-hint').textContent = e.message;
    $('#btn-connect').disabled = true;
    return;
  }
  // Anvil mines instantly, so poll for receipts quickly there; Sepolia blocks are 12s.
  // Explicit RPCs: viem's default Sepolia endpoint rejects log queries over 100 blocks, which
  // breaks the activity history. Tenderly serves 5,000-block log ranges over deep history;
  // publicnode is the backup for everything else.
  const transport = LOCAL ? http(LOCAL_RPC) : fallback([
    http('https://sepolia.gateway.tenderly.co'),
    http('https://ethereum-sepolia-rpc.publicnode.com'),
  ]);
  state.pub = createPublicClient({ chain, transport, pollingInterval: LOCAL ? 500 : 4_000 });
  renderContracts();

  $('#btn-connect').onclick = () => connect().catch((e) => toast(walletError(e)));
  $('#btn-approve').onclick = approve;
  $('#btn-swap').onclick = swap;
  document.querySelectorAll('[data-faucet]').forEach((b) => { b.onclick = () => state.account ? faucet(b.dataset.faucet) : toast('Connect first'); });
  $('#btn-flip').onclick = () => { $('#sell').value = buySym(); updateQuote(); };
  $('#sell').onchange = updateQuote;
  let t;
  const debounced = () => { clearTimeout(t); t = setTimeout(updateQuote, 250); };
  $('#amount').oninput = debounced;
  $('#slippage').oninput = () => { if (state.quote) $('#min-out').textContent = `min ${fmt(minOut(state.quote), 6)} ${buySym()}`; };
  updateQuote();
}

main();
