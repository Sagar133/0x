// Tab switching by URL hash (#demo, #how, #gas), so each tab has a link you can share.
(function () {
  const tabs = ['demo', 'how', 'gas'];
  function show() {
    const id = tabs.includes(location.hash.slice(1)) ? location.hash.slice(1) : 'demo';
    for (const t of tabs) {
      const panel = document.getElementById('tab-' + t);
      const btn = document.getElementById('tab-btn-' + t);
      panel.hidden = t !== id;
      btn.setAttribute('aria-selected', String(t === id));
    }
    document.dispatchEvent(new CustomEvent('tabshown', { detail: id }));
  }
  window.addEventListener('hashchange', () => { show(); window.scrollTo(0, 0); });
  // Table-of-contents links scroll within a tab without changing the tab's hash.
  document.addEventListener('click', (e) => {
    const a = e.target.closest('[data-jump]');
    if (!a) return;
    e.preventDefault();
    document.getElementById(a.dataset.jump)?.scrollIntoView({ behavior: 'smooth', block: 'start' });
  });
  show();
})();
