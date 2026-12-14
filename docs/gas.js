// Gas & assembly tab. Draws everything from the JSON the benchmarks write
// (docs/gas/*.json), so the page cannot drift from the measurements.

const $ = (s) => document.querySelector(s);
const n = (v) => Number(v).toLocaleString('en-US');
const pct = (a, b) => `${((a / b - 1) * 100).toFixed(1)}%`;
const times = (big, small) => `${(big / small).toFixed(big / small < 10 ? 1 : 0)}×`;

let loaded = false;

async function load() {
  if (loaded) return;
  loaded = true;
  try {
    const [micro, swap, zx] = await Promise.all(
      ['micro', 'swap', 'zerox'].map((f) => fetch(`gas/${f}.json`, { cache: 'no-store' }).then((r) => {
        if (!r.ok) throw new Error(`gas/${f}.json: ${r.status}`);
        return r.json();
      })),
    );
    render(micro, swap, zx);
  } catch (e) {
    $('#gas-tiles').innerHTML = `<p class="err">Could not load the measurements (${e.message}).</p>`;
  }
}

// ---------------------------------------------------------------- tooltip

function tip(el, html) {
  const t = $('#viz-tip');
  const show = (ev) => {
    t.innerHTML = html;
    t.hidden = false;
    const x = Math.min(ev.clientX + 12, window.innerWidth - t.offsetWidth - 8);
    t.style.left = `${x}px`;
    t.style.top = `${ev.clientY + 14}px`;
  };
  el.addEventListener('mousemove', show);
  el.addEventListener('mouseleave', () => { t.hidden = true; });
  el.addEventListener('focus', (ev) => {
    const r = el.getBoundingClientRect();
    show({ clientX: r.left, clientY: r.bottom });
  });
  el.addEventListener('blur', () => { t.hidden = true; });
  el.tabIndex = 0;
}

// One series, horizontal bars, value labels on every bar (few bars, so each gets one).
function bars(container, rows, { highlight } = {}) {
  const max = Math.max(...rows.map((r) => r.value));
  container.innerHTML = '';
  for (const r of rows) {
    const row = document.createElement('div');
    row.className = 'bar-row';
    const label = document.createElement('div');
    label.className = 'bar-label';
    label.textContent = r.label;
    const track = document.createElement('div');
    track.className = 'bar-track';
    const bar = document.createElement('div');
    bar.className = 'bar' + (highlight?.(r) ? ' hl' : '');
    // Reserve fixed room for the value label, then scale bars in what is left.
    bar.style.width = `calc((100% - 72px) * ${r.value / max})`;
    const val = document.createElement('span');
    val.className = 'bar-val';
    val.textContent = n(r.value);
    track.append(bar, val);
    row.append(label, track);
    tip(row, `<b>${r.label}</b><br>${n(r.value)} gas${r.note ? `<br><span class="muted">${r.note}</span>` : ''}`);
    container.appendChild(row);
  }
}

// ---------------------------------------------------------------- render

const MICRO = [
  ['pathHop', 'Read one path hop', 'Three mload + shifts vs a byte-by-byte loop with bounds checks'],
  ['calldataSplice', 'Write the amount into calldata', 'One mstore vs copying 32 bytes one at a time'],
  ['poolAddress', 'CREATE2 pool address', 'Hash in scratch memory vs abi.encode + abi.encodePacked'],
  ['erc20Transfer', 'ERC-20 transfer (USDT-safe)', 'Calldata built in scratch space vs abi.encodeCall + abi.decode'],
  ['ternary', 'Branchless select', 'xor/mul trick (0x Ternary.sol) vs c ? x : y'],
  ['revertBubble', 'Bubble a revert', 'revert(ptr, len) vs revert CallFailed(bytes); whole external call measured'],
  ['guardSlot', 'Reentrancy guard slot', 'Transient storage (EIP-1153) vs a storage slot, before refunds'],
];

function set(key, text) {
  document.querySelectorAll(`[data-k="${key}"]`).forEach((el) => { el.textContent = text; });
}

function render(micro, swap, zx) {
  // ---- tiles
  const gap = swap.settlerWarmDirect - swap.router02;
  const zRouter = zx.vipUsdcWeth.find((r) => r.name === 'UniswapRouter V3').gas;
  const zSettler = zx.vipUsdcWeth.find((r) => r.name === 'Settler VIP (warm)').gas;
  const a = zx.assemblyInSrc;
  $('#gas-tiles').innerHTML = `
    <div class="tile"><div class="big">+${n(gap)}</div><div>gas for MiniSettler's safety model over Uniswap's router (+${pct(swap.settlerWarmDirect, swap.router02)})</div></div>
    <div class="tile"><div class="big">+${n(zSettler - zRouter)}</div><div>for 0x Settler VIP over Uniswap's router, from 0x's published figures (+${pct(zSettler, zRouter)})</div></div>
    <div class="tile"><div class="big">${times(micro.pathHop.solidity, micro.pathHop.assembly)}</div><div>cheaper path parsing with assembly than a Solidity byte loop</div></div>
    <div class="tile"><div class="big">${a.filesWithAssembly}<span class="of">/${a.solidityFiles}</span></div><div>0x Settler source files that use assembly (${a.occurrences} blocks)</div></div>`;

  // ---- swap chart
  bars($('#chart-swap'), [
    { label: 'Uniswap SwapRouter02', value: swap.router02, note: 'Pre-approved router; plain transferFrom' },
    { label: 'MiniSettler, pool pays you', value: swap.settlerWarmDirect, note: 'Permit2 signature; no final _settle transfer' },
    { label: 'MiniSettler, via _settle', value: swap.settlerWarmViaSettle, note: 'What this page does: the settler checks your minimum on its own balance' },
    { label: 'MiniSettler, first nonce in word', value: swap.settlerColdNonce, note: 'Permit2 writes a fresh nonce word (zero to nonzero)' },
  ], { highlight: (r) => r.label.startsWith('Uniswap') });
  $('#swap-note').textContent = `Measured at Sepolia block ${n(swap.block)}. ${swap._note}.`;

  // ---- 0x chart
  bars($('#chart-0x'), zx.vipUsdcWeth.map((r) => ({ label: r.name, value: r.gas })), { highlight: (r) => r.label.startsWith('UniswapRouter') });
  set('zx-diff', `${n(zSettler - zRouter)} gas (${pct(zSettler, zRouter)})`);
  const zAh = zx.vipUsdcWeth.find((r) => r.name === 'AllowanceHolder VIP').gas;
  set('zx-ah', `${n(zAh - zRouter)} gas (${pct(zAh, zRouter)})`);
  const c = Object.fromEntries(zx.custodyUsdcWeth.map((r) => [r.name, r.gas]));
  set('zx-custody', `${n(c.Settler)} vs ${n(c['0x V4 TransformERC20'])} gas, ${((1 - c.Settler / c['0x V4 TransformERC20']) * 100).toFixed(0)}% less`);
  $('#zx-source').textContent = `Source: ${zx._source}`;

  // ---- micro table
  const tbody = $('#table-micro tbody');
  tbody.innerHTML = '';
  for (const [key, label, how] of MICRO) {
    const m = micro[key];
    const max = Math.max(m.assembly, m.solidity);
    const tr = document.createElement('tr');
    tr.innerHTML = `
      <td><b>${label}</b><div class="muted small">${how}</div></td>
      <td class="num">${n(m.assembly)}</td>
      <td class="num">${n(m.solidity)}</td>
      <td class="num">${n(m.solidity - m.assembly)}</td>
      <td class="barcol"><div class="pair">
        <div class="pbar s1" style="width:${Math.max((m.assembly / max) * 100, 0.8)}%"></div>
        <div class="pbar s2" style="width:${(m.solidity / max) * 100}%"></div>
      </div></td>`;
    let extra = '';
    if (m.solidityCalldataSlice) extra = `<br>Solidity calldata slices: ${n(m.solidityCalldataSlice)}`;
    tip(tr.querySelector('.pair'), `<b>${label}</b><br>Assembly: ${n(m.assembly)}<br>Solidity: ${n(m.solidity)}${extra}`);
    tbody.appendChild(tr);
    if (m.solidityCalldataSlice) {
      const sub = document.createElement('tr');
      sub.className = 'subrow';
      sub.innerHTML = `<td class="muted small">…same, idiomatic Solidity with calldata slices <code>p[o:o+20]</code></td>
        <td></td><td class="num">${n(m.solidityCalldataSlice)}</td><td class="num">${n(m.solidityCalldataSlice - m.assembly)}</td>
        <td class="barcol"><div class="pair"><div class="pbar s2" style="width:${(m.solidityCalldataSlice / max) * 100}%"></div></div></td>`;
      tbody.appendChild(sub);
    }
  }

  // ---- numbers inside the trade-offs text
  set('hop-x', times(micro.pathHop.solidity, micro.pathHop.assembly));
  set('hop-slice', times(micro.pathHop.solidityCalldataSlice, micro.pathHop.assembly));
  set('splice-x', times(micro.calldataSplice.solidity, micro.calldataSplice.assembly));
  set('pool-saved', n(micro.poolAddress.solidity - micro.poolAddress.assembly));
  set('xfer-saved', n(micro.erc20Transfer.solidity - micro.erc20Transfer.assembly));
  set('xfer-pct', `${((1 - micro.erc20Transfer.assembly / micro.erc20Transfer.solidity) * 100).toFixed(1)}%`);
  set('tern-saved', n(micro.ternary.solidity - micro.ternary.assembly));
  set('bub-saved', n(micro.revertBubble.solidity - micro.revertBubble.assembly));
  set('guard-x', times(micro.guardSlot.solidity, micro.guardSlot.assembly));
}

document.addEventListener('tabshown', (e) => { if (e.detail === 'gas') load(); });
if (location.hash === '#gas') load();
