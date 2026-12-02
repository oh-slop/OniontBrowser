// Downlevel shim. Two roles:
//  1. Injected as the first script of every HTML document by the tweak (page mode).
//  2. Evaluated in a bare JSContext inside com.apple.WebKit.Networking to fix .css files
//     (no `document`; only exposes __downlevelFixCSS).
// Keep this file free of the sequence "less-than followed by a letter" (it is inlined in a script tag).
(function (g) {
	'use strict';
	if (g.__downlevel) return;
	g.__downlevel = true;

	// ---------- CSS text helpers ----------
	function skipString(s, i) {
		var q = s[i];
		for (i++; i < s.length; i++) {
			if (s[i] === '\\') i++;
			else if (s[i] === q) return i;
		}
		return s.length;
	}
	function skipComment(s, i) {
		var e = s.indexOf('*/', i + 2);
		return e === -1 ? s.length : e + 1;
	}
	function matchParen(s, i) {
		var d = 0;
		for (; i < s.length; i++) {
			var c = s[i];
			if (c === '"' || c === "'") i = skipString(s, i);
			else if (c === '/' && s[i + 1] === '*') i = skipComment(s, i);
			else if (c === '(') d++;
			else if (c === ')' && --d === 0) return i;
		}
		return -1;
	}
	function splitTopLevel(s, sep) {
		var out = [], d = 0, start = 0;
		for (var i = 0; i < s.length; i++) {
			var c = s[i];
			if (c === '"' || c === "'") i = skipString(s, i);
			else if (c === '(') d++;
			else if (c === ')') d--;
			else if (c === sep && d === 0) { out.push(s.slice(start, i)); start = i + 1; }
		}
		out.push(s.slice(start));
		return out;
	}

	var stats = { lightDark: 0, subgrid: 0, colorScheme: 0 };

	// light-dark(A, B) -> var(--dl-light, A) var(--dl-dark, B)
	// Exactly one of --dl-light / --dl-dark is `initial` (guaranteed-invalid -> fallback used),
	// the other is empty (substitutes nothing). Same trick lightningcss uses.
	function lowerLightDark(s) {
		var re = /light-dark\(/ig, out = '', last = 0, m;
		while ((m = re.exec(s))) {
			var open = m.index + m[0].length - 1, close = matchParen(s, open);
			if (close === -1) break;
			var args = splitTopLevel(s.slice(open + 1, close), ',');
			if (args.length !== 2) continue;
			out += s.slice(last, m.index) +
				'var(--dl-light,' + lowerLightDark(args[0].trim()) + ') var(--dl-dark,' + lowerLightDark(args[1].trim()) + ')';
			last = close + 1;
			re.lastIndex = last;
			stats.lightDark++;
		}
		return last ? out + s.slice(last) : s;
	}

	// Per-block declaration fixes (handles CSS nesting: each block has its own declarations).
	function fixBlocks(s) {
		var edits = [], stack = [[]], segStart = 0;
		function addDecl(a, b) {
			var text = s.slice(a, b), colon = text.indexOf(':');
			if (colon === -1) return;
			var name = text.slice(0, colon).trim().toLowerCase();
			if (!/^-?[a-z][a-z-]*$/.test(name)) return;
			stack[stack.length - 1].push({ name: name, value: text.slice(colon + 1), valueStart: a + colon + 1, end: b });
		}
		function check(decls) {
			var d = {};
			decls.forEach(function (x) { d[x.name] = x; });
			['column', 'row'].forEach(function (axis) {
				var tpl = d['grid-template-' + axis + 's'];
				if (!tpl || !/^\s*subgrid\b/i.test(tpl.value)) return;
				// WebKit 16 auto-spans a subgrid over as many tracks as it has children unless the
				// span is explicit. Spec default is span 1, so making it explicit is harmless elsewhere.
				var sh = d['grid-' + axis];
				if (sh) {
					if (sh.value.indexOf('/') === -1 && !/span/i.test(sh.value)) {
						var bang = sh.value.indexOf('!');
						var at = bang === -1 ? sh.end : sh.valueStart + bang;
						edits.push({ at: at, text: ' / span 1 ' });
						stats.subgrid++;
					}
				} else {
					var st = d['grid-' + axis + '-start'];
					if (st && !d['grid-' + axis + '-end'] && !/span|auto/i.test(st.value)) {
						edits.push({ at: st.end, text: ';grid-' + axis + '-end:span 1' });
						stats.subgrid++;
					}
				}
			});
			var cs = d['color-scheme'];
			if (cs) {
				var w = cs.value.replace(/!important/i, '').trim().toLowerCase().split(/\s+/);
				var light = w.indexOf('light') !== -1, dark = w.indexOf('dark') !== -1;
				if (light !== dark) {
					edits.push({ at: cs.end, text: ';--dl-light:' + (light ? 'initial' : ' ') + ';--dl-dark:' + (dark ? 'initial' : ' ') });
					stats.colorScheme++;
				}
			}
		}
		for (var i = 0; i < s.length; i++) {
			var c = s[i];
			if (c === '"' || c === "'") { i = skipString(s, i); continue; }
			if (c === '/' && s[i + 1] === '*') { i = skipComment(s, i); continue; }
			if (c === '(') { var e = matchParen(s, i); if (e !== -1) i = e; continue; }
			if (c === '{') { stack.push([]); segStart = i + 1; continue; }
			if (c === ';' || c === '}') {
				addDecl(segStart, i);
				if (c === '}') {
					var b = stack.pop();
					if (!stack.length) stack.push([]);
					check(b);
				}
				segStart = i + 1;
			}
		}
		check(stack[0]);  // bare declaration lists (e.g. style attributes)
		if (!edits.length) return s;
		edits.sort(function (a, b) { return b.at - a.at; });
		edits.forEach(function (e) { s = s.slice(0, e.at) + e.text + s.slice(e.at); });
		return s;
	}

	function fixCSS(s) {
		if (typeof s !== 'string') return s;
		var lower = s.toLowerCase();
		if (lower.indexOf('light-dark(') === -1 && lower.indexOf('subgrid') === -1 && lower.indexOf('color-scheme') === -1) return s;
		return fixBlocks(lowerLightDark(s));
	}
	g.__downlevelFixCSS = fixCSS;
	g.__downlevelStats = stats;

	if (typeof document === 'undefined') return;  // Networking-process JSContext: done.

	// ---------- page mode ----------
	try {
		// Constructable / programmatic stylesheets (CSS-in-JS, web components).
		var P = g.CSSStyleSheet && g.CSSStyleSheet.prototype;
		if (P) {
			var rs = P.replaceSync, rp = P.replace, ir = P.insertRule;
			if (rs) P.replaceSync = function (t) { return rs.call(this, fixCSS(String(t))); };
			if (rp) P.replace = function (t) { return rp.call(this, fixCSS(String(t))); };
			if (ir) P.insertRule = function (r) {
				var a = Array.prototype.slice.call(arguments);
				a[0] = fixCSS(String(r));
				return ir.apply(this, a);
			};
		}

		// style elements, including ones inside shadow roots.
		var seen = new WeakMap();
		function fixStyle(el) {
			var t = el.textContent;
			if (seen.get(el) === t) return;
			var f = fixCSS(t);
			seen.set(el, f);
			if (f !== t) el.textContent = f;
		}
		function scan(root) {
			if (root.querySelectorAll) Array.prototype.forEach.call(root.querySelectorAll('style'), fixStyle);
		}
		var queued = false;
		var mo = new MutationObserver(function (recs) {
			recs.forEach(function (r) {
				if (r.type === 'characterData') {
					var p = r.target.parentNode;
					if (p && p.localName === 'style') fixStyle(p);
					return;
				}
				if (r.target.localName === 'style') { fixStyle(r.target); return; }
				Array.prototype.forEach.call(r.addedNodes, function (n) {
					if (n.nodeType !== 1) return;
					if (n.localName === 'style') fixStyle(n); else scan(n);
				});
			});
			scheduleRoot();
		});
		function observe(root) {
			mo.observe(root, { childList: true, subtree: true, characterData: true });
			scan(root);
		}
		observe(document);
		var as = Element.prototype.attachShadow;
		if (as) Element.prototype.attachShadow = function () {
			var r = as.apply(this, arguments);
			try { observe(r); } catch (e) {}
			return r;
		};

		// Root light/dark state for light-dark(). Set through CSSOM (not a style tag) so CSP can't block it.
		var mq = g.matchMedia ? g.matchMedia('(prefers-color-scheme: dark)') : null;
		function updateRoot() {
			queued = false;
			var de = document.documentElement;
			if (!de) return;
			var cs = (g.getComputedStyle(de).colorScheme || '').toLowerCase();
			if (!cs || cs === 'normal') {
				var meta = document.querySelector('meta[name="color-scheme"]');
				cs = meta ? (meta.content || '').toLowerCase() : '';
			}
			var light = cs.indexOf('light') !== -1, dark = cs.indexOf('dark') !== -1;
			var useDark = dark && (!light || (mq && mq.matches));
			var l = useDark ? ' ' : 'initial', d = useDark ? 'initial' : ' ';
			if (de.style.getPropertyValue('--dl-light') !== l) de.style.setProperty('--dl-light', l);
			if (de.style.getPropertyValue('--dl-dark') !== d) de.style.setProperty('--dl-dark', d);
		}
		function scheduleRoot() {
			if (queued) return;
			queued = true;
			(g.requestAnimationFrame || setTimeout)(updateRoot);
		}
		updateRoot();
		if (mq && mq.addEventListener) mq.addEventListener('change', updateRoot);
		document.addEventListener('DOMContentLoaded', updateRoot);
		g.addEventListener('load', updateRoot);
		new MutationObserver(scheduleRoot).observe(document.documentElement, { attributes: true });

		// Subresource integrity: rewritten files would fail their hashes.
		[g.HTMLScriptElement, g.HTMLLinkElement].forEach(function (C) {
			if (!C) return;
			var d = Object.getOwnPropertyDescriptor(C.prototype, 'integrity');
			if (d && d.set) Object.defineProperty(C.prototype, 'integrity', {
				configurable: true, enumerable: d.enumerable, get: d.get, set: function () {}
			});
		});
		var sa = Element.prototype.setAttribute;
		Element.prototype.setAttribute = function (n, v) {
			if (typeof n === 'string' && n.toLowerCase() === 'integrity' &&
				(this.localName === 'script' || this.localName === 'link')) return;
			return sa.call(this, n, v);
		};
		var f = g.fetch;
		if (f) g.fetch = function (input, init) {
			if (init && init.integrity) { init = Object.assign({}, init); delete init.integrity; }
			return f.call(this, input, init);
		};
	} catch (e) {
		if (g.console) g.console.warn('[Downlevel] shim error', e);
	}
})(typeof globalThis !== 'undefined' ? globalThis : this);
