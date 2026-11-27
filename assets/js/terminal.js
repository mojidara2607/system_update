// terminal.js - Live console panel: shows runtime/stream.log

class TerminalManager {
    constructor(containerId) {
        this.container = document.getElementById(containerId);
        this.autoScroll = true;
        this.hidden = 0;      // lines hidden by "Clear"
        this.last = '';
        this.total = 0;

        if (this.container) {
            // Stop auto-scrolling while the user reads older lines.
            this.container.addEventListener('scroll', () => {
                const c = this.container;
                this.autoScroll = c.scrollHeight - c.scrollTop - c.clientHeight < 40;
            });
        }
    }

    async refresh(url, headers) {
        try {
            const res = await fetch(url, { headers, cache: 'no-store' });
            if (!res.ok) return;
            const data = await res.json();
            this.render(Array.isArray(data.lines) ? data.lines.map(String) : []);
        } catch (e) {
            // The next poll tries again.
        }
    }

    render(lines) {
        if (!this.container) return;
        // A new run starts a new, shorter log.
        if (lines.length < this.hidden) this.hidden = 0;
        this.total = lines.length;
        const visible = lines.slice(this.hidden);
        const key = visible.join('\n');
        if (key === this.last) return;
        this.last = key;

        this.container.innerHTML = visible.length
            ? visible.map(l => `<div class="font-mono text-xs leading-relaxed py-0.5 break-words ${this.colour(l)}">${this.escapeHtml(l)}</div>`).join('')
            : '<div class="text-slate-500">// No output yet. Start an update to see it here.</div>';

        if (this.autoScroll) this.container.scrollTop = this.container.scrollHeight;
    }

    colour(line) {
        if (line.includes('SUCCESS')) return 'text-emerald-400 font-semibold';
        if (line.includes('FAILED')) return 'text-rose-400 font-semibold';
        if (line.includes('CANCELLED') || line.includes('Waiting')) return 'text-amber-300 font-semibold';
        if (line.includes('Upgrading:')) return 'text-amber-300';
        if (line.includes('INFO:')) return 'text-sky-400';
        if (line.includes('===')) return 'text-indigo-400 font-bold';
        return 'text-gray-300';
    }

    escapeHtml(str) {
        return str.replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;');
    }

    clear() {
        this.hidden = this.total;
        this.last = null;
        if (this.container) this.container.innerHTML = '<div class="text-slate-500">// Cleared. New output appears here.</div>';
    }

    text() {
        return this.container ? this.container.innerText : '';
    }
}

window.TerminalManager = TerminalManager;
