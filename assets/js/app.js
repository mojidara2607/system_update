// app.js - Winget Pulse dashboard
document.addEventListener('DOMContentLoaded', () => {
    const HEADERS = { 'X-Winget-Pulse': '1' };
    const $ = id => document.getElementById(id);

    // api.php answers under Apache, the PHP server and the PowerShell server alike.
    function apiUrl(action, params = {}) {
        return 'api.php?' + new URLSearchParams({ action, ...params }).toString();
    }

    async function apiGet(action, params) {
        const res = await fetch(apiUrl(action, params), { headers: HEADERS, cache: 'no-store' });
        return res.json();
    }

    async function apiPost(action, body) {
        const res = await fetch(apiUrl(action), {
            method: 'POST',
            headers: { ...HEADERS, 'Content-Type': 'application/json' },
            body: JSON.stringify(body || {})
        });
        return res.json();
    }

    const state = {
        updates: [],
        system: {},
        currentTab: 'all',
        searchQuery: '',
        sortBy: 'admin',
        scanning: false,
        starting: false,
        status: { isRunning: false },
        lastJobRunning: null,
        offline: 0
    };

    const el = {};
    ['scanBtn', 'scanLabel', 'lastScanTime', 'totalCount', 'userCount', 'adminCount', 'engineStatus', 'updateUserBtn',
        'updateAdminBtn', 'downloadBatBtn', 'searchInput', 'sortSelect', 'packagesGrid', 'emptyState', 'emptyTitle', 'emptyText',
        'progressBar', 'progressFill', 'progressLabel', 'progressStep', 'progressPercent', 'osBadge', 'wingetBadge', 'privilegeBadge',
        'confirmModal', 'confirmTitle', 'confirmText', 'confirmOkBtn', 'confirmCancelBtn', 'resetStatusBtn', 'toastContainer',
        'resultsPanel', 'resultsTitle', 'resultsList', 'resultsClose', 'scanError', 'termClearBtn', 'termCopyBtn'
    ].forEach(id => { el[id] = $(id); });

    const terminal = new window.TerminalManager('terminalOutput');

    function esc(v) {
        return String(v ?? '').replace(/[&<>"']/g, c => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c]));
    }

    const isUserApp = p => !p.requiresAdmin;
    const bulkUser = () => state.updates.filter(p => isUserApp(p) && !p.manualOnly);
    const bulkAdmin = () => state.updates.filter(p => !isUserApp(p) && !p.manualOnly);

    function icons() {
        if (window.lucide) window.lucide.createIcons();
    }

    // ------------------------------------------------------------ feedback

    function playChime(type) {
        try {
            const ctx = new (window.AudioContext || window.webkitAudioContext)();
            const osc = ctx.createOscillator();
            const gain = ctx.createGain();
            osc.connect(gain);
            gain.connect(ctx.destination);
            const [a, b, at, end] = type === 'success' ? [587.33, 880, 0.1, 0.3] : [440, 659.25, 0.08, 0.22];
            osc.frequency.setValueAtTime(a, ctx.currentTime);
            osc.frequency.setValueAtTime(b, ctx.currentTime + at);
            gain.gain.setValueAtTime(0.07, ctx.currentTime);
            gain.gain.exponentialRampToValueAtTime(0.001, ctx.currentTime + end);
            osc.start();
            osc.stop(ctx.currentTime + end);
        } catch (e) { /* no audio */ }
    }

    function showToast(message, type = 'info', ms = 5000) {
        const colors = {
            success: 'border-emerald-300 bg-emerald-50 text-emerald-800',
            warning: 'border-amber-300 bg-amber-50 text-amber-800',
            error: 'border-rose-300 bg-rose-50 text-rose-800',
            info: 'border-indigo-200 bg-indigo-50 text-indigo-900'
        };
        const toast = document.createElement('div');
        toast.className = `pointer-events-auto flex items-center gap-3 px-4 py-3 rounded-xl border shadow-lg transition-all duration-300 text-xs font-semibold ${colors[type] || colors.info}`;
        toast.innerHTML = `<div class="flex-1">${esc(message)}</div><button class="opacity-60 hover:opacity-100 p-1 text-base leading-none" aria-label="Close">&times;</button>`;
        toast.querySelector('button').onclick = () => toast.remove();
        el.toastContainer.appendChild(toast);
        setTimeout(() => {
            toast.classList.add('opacity-0');
            setTimeout(() => toast.remove(), 300);
        }, ms);
    }

    function confirmDialog(title, text, okLabel) {
        return new Promise(resolve => {
            el.confirmTitle.textContent = title;
            el.confirmText.textContent = text;
            el.confirmOkBtn.textContent = okLabel;
            el.confirmModal.classList.remove('hidden');
            const done = value => {
                el.confirmModal.classList.add('hidden');
                el.confirmOkBtn.onclick = el.confirmCancelBtn.onclick = null;
                resolve(value);
            };
            el.confirmOkBtn.onclick = () => done(true);
            el.confirmCancelBtn.onclick = () => done(false);
        });
    }

    // ---------------------------------------------------------------- scan

    function setScanning(on) {
        state.scanning = on;
        $('scanSpinner').classList.toggle('hidden', !on);  // looked up each time: lucide replaces the element
        el.scanLabel.textContent = on ? 'Scanning...' : 'Scan Updates';
        el.scanBtn.classList.toggle('opacity-60', on);
        el.scanBtn.classList.toggle('pointer-events-none', on);
    }

    function applyScan(data) {
        state.updates = Array.isArray(data.updates) ? data.updates : [];
        state.system = data.system || {};
        state.hasData = !!data.hasData;
        renderSystemInfo();
        renderMetrics();
        renderPackages();
        el.scanError.classList.toggle('hidden', !data.scanError);
        el.scanError.textContent = data.scanError ? `Scan failed: ${data.scanError}` : '';
    }

    // The scan runs in the background, so the page never freezes while winget works.
    async function scanUpdates(force) {
        if (state.scanning) return;
        setScanning(true);
        try {
            let data = await apiGet('check', force ? { refresh: '1' } : {});
            if (data.success === false) throw new Error(data.error || 'Scan failed');
            const wasScanning = data.scanning;
            applyScan(data);
            const until = Date.now() + 215000;
            while (data.scanning && Date.now() < until) {
                await new Promise(r => setTimeout(r, 1500));
                data = await apiGet('check', { poll: '1' });
            }
            applyScan(data);
            if (data.scanError) {
                showToast(`Scan failed: ${data.scanError}`, 'error', 9000);
            } else if (wasScanning) {
                showToast(state.updates.length ? `Scan complete: ${state.updates.length} update(s) available.` : 'Scan complete: everything is up to date.', 'success');
            }
        } catch (err) {
            console.error('Scan error:', err);
            showToast('Cannot reach Winget Pulse. Is the server still running?', 'error');
        } finally {
            setScanning(false);
            renderPackages();
        }
    }

    // -------------------------------------------------------------- render

    function renderSystemInfo() {
        const s = state.system;
        if (s.osName) el.osBadge.textContent = s.osName;
        if (s.wingetVersion) el.wingetBadge.textContent = `Winget ${s.wingetVersion}`;
        if (s.lastScan) el.lastScanTime.textContent = `Last scan: ${s.lastScan}`;
        if (s.isAdmin !== undefined) {
            el.privilegeBadge.textContent = s.isAdmin ? 'Elevated (Admin)' : 'Standard User';
            el.privilegeBadge.className = 'px-3 py-1 text-xs font-semibold rounded-full border ' + (s.isAdmin
                ? 'bg-emerald-50 text-emerald-700 border-emerald-200'
                : 'bg-slate-100 text-slate-700 border-slate-200');
        }
    }

    function renderMetrics() {
        el.totalCount.textContent = state.updates.length;
        el.userCount.textContent = state.updates.filter(isUserApp).length;
        el.adminCount.textContent = state.updates.filter(p => !isUserApp(p)).length;
        updateButtons();
    }

    function busy() {
        return state.starting || !!state.status.isRunning;
    }

    function updateButtons() {
        const b = busy();
        const set = (btn, count, label) => {
            btn.classList.toggle('opacity-50', b || count === 0);
            btn.classList.toggle('cursor-not-allowed', b);
            btn.title = b ? 'An update is running. Wait for it to finish or press Cancel.' : label;
        };
        set(el.updateUserBtn, bulkUser().length, `Update ${bulkUser().length} normal app(s)`);
        set(el.updateAdminBtn, bulkAdmin().length, `Update ${bulkAdmin().length} app(s) that need administrator rights`);
        document.querySelectorAll('.update-single-btn').forEach(btn => {
            btn.classList.toggle('opacity-50', b);
            btn.classList.toggle('cursor-not-allowed', b);
        });
    }

    function filteredUpdates() {
        let list = state.updates.filter(p => state.currentTab === 'all' || (state.currentTab === 'user') === isUserApp(p));
        const q = state.searchQuery.trim().toLowerCase();
        if (q) list = list.filter(p => [p.name, p.id, p.availableVersion].some(v => String(v || '').toLowerCase().includes(q)));
        const by = key => (a, b) => String(a[key]).localeCompare(String(b[key]));
        if (state.sortBy === 'name') list.sort(by('name'));
        else if (state.sortBy === 'id') list.sort(by('id'));
        else list.sort((a, b) => (b.requiresAdmin ? 1 : 0) - (a.requiresAdmin ? 1 : 0) || by('name')(a, b));
        return list;
    }

    function cardHtml(p) {
        const user = isUserApp(p);
        const badge = user
            ? '<i data-lucide="user-check" class="w-3.5 h-3.5"></i> Normal (No Admin)'
            : '<i data-lucide="shield-alert" class="w-3.5 h-3.5"></i> Admin Required';
        const button = user
            ? '<i data-lucide="download" class="w-3.5 h-3.5"></i> Update Now'
            : '<i data-lucide="shield" class="w-3.5 h-3.5"></i> Update as Admin';
        const buttonColor = user
            ? 'bg-emerald-600 hover:bg-emerald-700 shadow-emerald-600/20'
            : 'bg-gradient-to-r from-amber-500 to-orange-500 hover:from-amber-600 hover:to-orange-600 shadow-amber-500/20';
        return `
            <div class="glass-card rounded-2xl p-5 flex flex-col justify-between relative overflow-hidden group">
                <div class="flex items-start justify-between gap-4 mb-3">
                    <div class="flex items-start gap-3 min-w-0">
                        <div class="w-10 h-10 shrink-0 rounded-xl flex items-center justify-center font-bold text-sm border ${user ? 'bg-emerald-50 text-emerald-700 border-emerald-200' : 'bg-amber-50 text-amber-700 border-amber-200'}">${esc(String(p.name || '?').charAt(0).toUpperCase())}</div>
                        <div class="min-w-0">
                            <h3 class="font-bold text-slate-900 group-hover:text-indigo-600 transition-colors text-sm line-clamp-1" title="${esc(p.name)}">${esc(p.name)}</h3>
                            <div class="flex items-center gap-2 mt-1 min-w-0">
                                <span class="font-mono text-[11px] text-slate-600 bg-slate-100 px-2 py-0.5 rounded border border-slate-200 truncate" title="${esc(p.id)}">${esc(p.id)}</span>
                                <button class="copy-id-btn text-slate-400 hover:text-slate-700 p-0.5 transition-colors" data-copy="${esc(p.id)}" title="Copy Package ID"><i data-lucide="copy" class="w-3 h-3"></i></button>
                            </div>
                        </div>
                    </div>
                    <span class="inline-flex shrink-0 items-center gap-1.5 px-2.5 py-1 rounded-full text-[11px] font-semibold ${user ? 'badge-user' : 'badge-admin'}">${badge}</span>
                </div>
                <div class="py-2.5 border-y border-slate-100 my-2 flex flex-wrap items-center justify-between gap-2 text-xs">
                    <div class="text-slate-500">Current: <span class="font-mono text-slate-800 font-medium">${esc(p.currentVersion)}</span></div>
                    <div class="flex items-center gap-1.5 text-indigo-600 font-semibold">
                        <i data-lucide="arrow-right" class="w-3.5 h-3.5"></i>
                        <span class="font-mono bg-indigo-50 px-2 py-0.5 rounded border border-indigo-200 text-indigo-700">${esc(p.availableVersion)}</span>
                    </div>
                </div>
                ${p.note ? `<p class="text-[11px] text-amber-700 bg-amber-50 border border-amber-200 rounded-lg px-2.5 py-1.5 mb-1">${esc(p.note)}</p>` : ''}
                <div class="flex items-center justify-between mt-2.5">
                    <span class="text-xs text-slate-400 flex items-center gap-1"><i data-lucide="database" class="w-3 h-3"></i> ${esc(p.source || 'winget')}</span>
                    <button data-id="${esc(p.id)}" class="update-single-btn px-4 py-2 rounded-xl text-xs font-bold text-white shadow-md transition-all flex items-center gap-1.5 active:scale-95 ${buttonColor}">${button}</button>
                </div>
            </div>`;
    }

    function renderPackages() {
        const list = filteredUpdates();
        el.packagesGrid.innerHTML = list.map(cardHtml).join('');
        el.emptyState.classList.toggle('hidden', list.length > 0);
        if (!list.length) {
            if (state.scanning && !state.updates.length) {
                el.emptyTitle.textContent = 'Scanning for updates...';
                el.emptyText.textContent = 'This usually takes 10 to 30 seconds.';
            } else if (!state.hasData) {
                el.emptyTitle.textContent = 'No scan yet';
                el.emptyText.textContent = 'Press Scan Updates to check your apps.';
            } else if (state.updates.length) {
                el.emptyTitle.textContent = 'Nothing in this view';
                el.emptyText.textContent = 'Change the tab or the search text.';
            } else {
                el.emptyTitle.textContent = 'All Clear! No Updates Found';
                el.emptyText.textContent = 'Your software packages are all running on their latest available versions.';
            }
        }
        icons();
        updateButtons();
    }

    // ------------------------------------------------------------- updates

    async function startUpdate(action, body, opening) {
        if (busy()) {
            showToast('An update is already running. Wait for it to finish or press Cancel.', 'warning');
            return;
        }
        state.starting = true;
        updateButtons();
        showToast(opening, opening.includes('YES') ? 'warning' : 'info', 8000);
        playChime('start');
        try {
            const data = await apiPost(action, body);
            if (!data.success) showToast(data.error || 'The update could not be started.', 'error', 8000);
        } catch (e) {
            showToast('Cannot reach Winget Pulse. Is the server still running?', 'error');
        } finally {
            state.starting = false;
            await pollOnce();
        }
    }

    el.packagesGrid.addEventListener('click', async e => {
        const copy = e.target.closest('.copy-id-btn');
        if (copy) {
            copyText(copy.dataset.copy, `Copied ${copy.dataset.copy}`);
            return;
        }
        const btn = e.target.closest('.update-single-btn');
        if (!btn) return;
        const pkg = state.updates.find(p => p.id === btn.dataset.id);
        if (!pkg) return;
        if (busy()) {
            showToast('An update is already running. Wait for it to finish or press Cancel.', 'warning');
            return;
        }
        if (pkg.manualOnly && !(await confirmDialog(`Update ${pkg.name}?`, pkg.note || '', 'Update anyway'))) return;
        startUpdate('update_single', { id: pkg.id, requiresAdmin: pkg.requiresAdmin },
            pkg.requiresAdmin ? `Click YES in the Windows permission prompt to update ${pkg.name}.` : `Opening the update window for ${pkg.name}...`);
    });

    el.updateUserBtn.addEventListener('click', () => {
        const n = bulkUser().length;
        if (!n && !busy()) return showToast('No normal apps need an update.', 'info');
        startUpdate('update_user', {}, `Opening the update window for ${n} app(s)...`);
    });

    el.updateAdminBtn.addEventListener('click', () => {
        const n = bulkAdmin().length;
        if (!n && !busy()) return showToast('No administrator apps need an update.', 'info');
        startUpdate('update_admin', {}, `Click YES in the Windows permission prompt to update ${n} app(s).`);
    });

    el.resetStatusBtn.addEventListener('click', async () => {
        try {
            const data = await apiPost('cancel');
            showToast(data.success ? (data.cancelling ? 'Stopping after the current step...' : 'Update cancelled.') : (data.error || 'Could not cancel.'), data.success ? 'info' : 'error');
        } catch (e) {
            showToast('Cannot reach Winget Pulse. Is the server still running?', 'error');
        }
        pollOnce();
    });

    el.downloadBatBtn.addEventListener('click', () => {
        window.location.href = apiUrl('generate_admin_bat');
        showToast('Downloading Run_Winget_Admin_Update.bat...', 'info');
    });

    // ------------------------------------------------------------- results

    const LOOK = {
        success: ['text-emerald-700 bg-emerald-50 border-emerald-200', 'Updated'],
        reboot: ['text-emerald-700 bg-emerald-50 border-emerald-200', 'Restart needed'],
        uptodate: ['text-sky-700 bg-sky-50 border-sky-200', 'Up to date'],
        unverified: ['text-sky-700 bg-sky-50 border-sky-200', 'Check'],
        inuse: ['text-amber-700 bg-amber-50 border-amber-200', 'App is open'],
        cancelled: ['text-slate-600 bg-slate-100 border-slate-200', 'Cancelled'],
        'needs-admin': ['text-amber-700 bg-amber-50 border-amber-200', 'Needs admin'],
        'needs-user': ['text-amber-700 bg-amber-50 border-amber-200', 'Moved'],
        failed: ['text-rose-700 bg-rose-50 border-rose-200', 'Failed']
    };

    function dismissed(jobId) {
        try { return localStorage.getItem('wp_dismissed') === jobId; } catch (e) { return false; }
    }

    function renderResults(s) {
        const results = Array.isArray(s.results) ? s.results : [];
        const show = !!s.jobId && !dismissed(s.jobId) && (results.length > 0 || (!s.isRunning && ['error', 'cancelled'].includes(s.phase)));
        el.resultsPanel.classList.toggle('hidden', !show);
        if (!show) return;
        el.resultsTitle.textContent = s.isRunning ? 'Results so far' : `Last update: ${s.message || 'finished'}`;
        el.resultsList.innerHTML = results.map(r => {
            const [cls, label] = LOOK[r.status] || LOOK.failed;
            return `<div class="flex items-start gap-3 py-2 border-t border-slate-100 first:border-t-0">
                <span class="shrink-0 mt-0.5 px-2 py-0.5 rounded-full border text-[11px] font-semibold ${cls}">${label}</span>
                <div class="min-w-0 text-xs"><span class="font-semibold text-slate-900">${esc(r.name)}</span>
                <span class="text-slate-500 break-words"> ${esc(r.message)}</span></div></div>`;
        }).join('');
    }

    el.resultsClose.addEventListener('click', () => {
        try { localStorage.setItem('wp_dismissed', state.status.jobId || ''); } catch (e) { /* private mode */ }
        el.resultsPanel.classList.add('hidden');
    });

    // -------------------------------------------------------------- status

    function renderStatus(s) {
        const dot = (color, ping, text) => `<span class="flex items-center gap-1.5 text-${color}-600 font-semibold"><span class="w-2 h-2 rounded-full bg-${color}-500 ${ping ? 'animate-ping' : ''}"></span> ${esc(text)}</span>`;
        el.progressBar.classList.toggle('hidden', !s.isRunning);
        if (s.isRunning) {
            const pct = s.progressPercent || 0;
            el.progressFill.style.width = `${Math.max(pct, 4)}%`;
            el.progressPercent.textContent = `${pct}%`;
            if (s.phase === 'running') {
                el.progressLabel.textContent = `Updating ${Math.min((s.completed || 0) + 1, s.total || 1)} of ${s.total || 1}: ${s.currentPackage || 'working...'}`;
                el.progressStep.textContent = s.cancelRequested ? 'Cancelling...' : (s.step || '');
            } else {
                el.progressLabel.textContent = s.currentPackage || 'Starting...';
                el.progressStep.textContent = s.phase === 'awaiting-uac' ? 'No prompt visible? Click the flashing shield icon in the taskbar.' : '';
            }
            el.engineStatus.innerHTML = s.phase === 'awaiting-uac' ? dot('amber', true, 'Waiting for permission') : dot('amber', true, `Busy (${pct}%)`);
        } else {
            el.engineStatus.innerHTML = dot('emerald', false, 'Engine Ready');
        }
        renderResults(s);
        updateButtons();
    }

    function jobFinished(s) {
        const results = Array.isArray(s.results) ? s.results : [];
        const bad = results.filter(r => !r.ok).length;
        if (s.phase === 'done' && !bad) {
            showToast(s.message || 'All updates finished.', 'success', 8000);
            playChime('success');
        } else if (s.phase === 'cancelled') {
            showToast(s.message || 'Update cancelled.', 'warning', 8000);
        } else {
            showToast(s.message || 'The update needs attention.', bad || s.phase === 'error' ? 'error' : 'info', 10000);
        }
        // Show what is really left, instead of the list from before the update.
        if (results.length) scanUpdates(true);
    }

    async function pollOnce() {
        try {
            const s = await apiGet('status');
            if (s.success === false) throw new Error(s.error);
            const was = state.lastJobRunning;
            state.status = s;
            state.offline = 0;
            renderStatus(s);
            if (s.isRunning) state.lastJobRunning = s.jobId;
            else if (was) {
                state.lastJobRunning = null;
                if (was === s.jobId) jobFinished(s);
            }
        } catch (e) {
            state.offline++;
            if (state.offline === 3) {
                el.engineStatus.innerHTML = '<span class="flex items-center gap-1.5 text-rose-600 font-semibold"><span class="w-2 h-2 rounded-full bg-rose-500"></span> Server not reachable</span>';
            }
        }
    }

    // One request at a time: overlapping polls would pile up on a single-threaded server.
    async function pollLoop() {
        await pollOnce();
        await terminal.refresh(apiUrl('logs'), HEADERS);
        setTimeout(pollLoop, state.status.isRunning ? 1000 : 3000);
    }

    // ------------------------------------------------------------ controls

    function copyText(text, message) {
        const ok = () => showToast(message, 'info');
        if (navigator.clipboard) navigator.clipboard.writeText(text).then(ok).catch(() => showToast('Copy was blocked by the browser.', 'warning'));
        else showToast('Copy is not available here.', 'warning');
    }

    document.querySelectorAll('.filter-tab').forEach(tab => {
        tab.onclick = () => {
            document.querySelectorAll('.filter-tab').forEach(t => {
                t.classList.remove('bg-white', 'text-indigo-700', 'font-bold', 'shadow-sm');
                t.classList.add('text-slate-600', 'hover:text-slate-900', 'font-medium');
            });
            tab.classList.add('bg-white', 'text-indigo-700', 'font-bold', 'shadow-sm');
            tab.classList.remove('text-slate-600', 'hover:text-slate-900', 'font-medium');
            state.currentTab = tab.dataset.tab;
            renderPackages();
        };
    });

    let searchTimeout;
    el.searchInput.addEventListener('input', e => {
        clearTimeout(searchTimeout);
        searchTimeout = setTimeout(() => {
            state.searchQuery = e.target.value;
            renderPackages();
        }, 80);
    });
    el.sortSelect.addEventListener('change', e => {
        state.sortBy = e.target.value;
        renderPackages();
    });
    el.scanBtn.addEventListener('click', () => scanUpdates(true));
    el.termClearBtn.addEventListener('click', () => terminal.clear());
    el.termCopyBtn.addEventListener('click', () => copyText(terminal.text(), 'Log copied.'));

    icons();
    scanUpdates(false);
    pollLoop();
});
