'use strict';
'require view';

/* Inlined before the first business-module request; never retry LuCI's cached rejection. */
async function loadPage() {
	const guard = new AbortController();
	const options = { signal: guard.signal };
	let pending, resume, timer, hidden = false;
	function stay() {
		if (hidden) return;
		clearTimeout(timer);
		resume?.();
		pending = null;
	}
	function leave() {
		pending ??= new Promise(resolve => { resume = resolve; });
		clearTimeout(timer);
		timer = setTimeout(stay, 10000);
	}
	if (window.navigation) {
		window.navigation.addEventListener('navigate', event => {
			if (event.defaultPrevented || event.hashChange || event.destination.sameDocument || event.downloadRequest != null)
				return;
			leave();
			event.signal.addEventListener('abort', stay, options);
			queueMicrotask(() => { if (event.defaultPrevented) stay(); });
		}, options);
	} else {
		window.addEventListener('beforeunload', leave, options);
	}
	window.addEventListener('pagehide', () => { hidden = true; leave(); clearTimeout(timer); }, options);
	window.addEventListener('pageshow', () => { if (hidden) { hidden = false; stay(); } }, options);
	try {
		const [controller] = await Promise.all([/* @MODULES@ */]);
		while (pending) await pending;
		return controller.page;
	} catch (error) {
		if (error?.message === 'XHR request aborted by browser')
			while (pending) await pending;
		throw error;
	} finally {
		guard.abort();
		clearTimeout(timer);
	}
}

return view.extend({
	async load() {
		this.page = await loadPage();
		/* Keep native defaults, custom handlers (including null), and one view identity. */
		for (const key of Object.keys(this.page))
			if (key !== 'load' && key !== 'render') this[key] = this.page[key];
		return this.page.load?.call(this);
	},
	render(data) { return this.page.render.call(this, data); }
});
