import Foundation

/// 点选屏蔽脚本：
///  · 规则按站点内嵌，documentStart 生效；元素一出现即处理（不再等页面全部加载完）
///  · 匹配容忍尺寸/类顺序变化；支持 id 精确匹配；扫描不再限制 2400 节点
///  · 规则更新时只恢复不再命中的元素；支持 SPA 路由切换
enum BrowserOverlayBlocker {
    static func script(rulesByHost: [String: [String]]) -> String {
        let mapJSON: String = {
            guard let data = try? JSONSerialization.data(withJSONObject: rulesByHost),
                  let text = String(data: data, encoding: .utf8) else { return "{}" }
            return text
        }()
        return """
        (function(){
          var RULES_BY_HOST = \(mapJSON);
          var RULES = [];
          var PARSED = [];
          var observer = null;
          var timer = null;
          var quickTimer = null;

          function normHost(h){
            h = String(h || '').toLowerCase();
            if (h.indexOf('www.') === 0) return h.substring(4);
            return h;
          }
          function hostsFor(h){
            h = String(h || '').toLowerCase();
            var out = [h];
            if (!h) return out;
            if (h.indexOf('www.') === 0) out.push(h.substring(4));
            else out.push('www.' + h);
            return out;
          }
          function rulesForHost(h){
            var out = [];
            var keys = hostsFor(h);
            for (var k = 0; k < keys.length; k++){
              var list = RULES_BY_HOST[keys[k]];
              if (list && list.length){
                for (var i = 0; i < list.length; i++){
                  if (out.indexOf(list[i]) < 0) out.push(list[i]);
                }
              }
            }
            return out;
          }
          function sig(el){
            try{
              var r = el.getBoundingClientRect();
              var cls = (el.className && typeof el.className === 'string')
                        ? el.className.trim().split(/\\s+/)[0] : '';
              var id = el.id ? ('#' + el.id) : '';
              return el.tagName.toLowerCase() + id + (cls ? ('.' + cls) : '') + '|' +
                     Math.round(r.width) + 'x' + Math.round(r.height);
            }catch(e){ return ''; }
          }
          function parseRule(rule){
            try{
              var s = String(rule || '');
              var p = s.split('|');
              var sel = p[0] || '';
              var dim = p.length > 1 ? p[1] : '';
              var tag = '';
              var id = '';
              var cls = '';
              var m = sel.match(/^([a-zA-Z0-9_-]+)/);
              if (m) tag = m[1].toLowerCase();
              var rest = sel.substring(m ? m[0].length : 0);
              var idm = rest.match(/#([\\w-]+)/);
              if (idm) id = idm[1];
              var clsm = rest.match(/\\.([\\w-]+)/);
              if (clsm) cls = clsm[1];
              var w = 0, h = 0;
              var dm = dim.match(/^(\\d+)x(\\d+)$/);
              if (dm){ w = parseInt(dm[1], 10); h = parseInt(dm[2], 10); }
              return { raw: s, tag: tag, id: id, cls: cls, w: w, h: h };
            }catch(e){ return null; }
          }
          function parseRules(list){
            var out = [];
            for (var i = 0; i < list.length; i++){
              var r = parseRule(list[i]);
              if (r) out.push(r);
            }
            return out;
          }
          function hasClass(el, cls){
            try{
              if (el.classList) return el.classList.contains(cls);
              return (' ' + (el.className || '') + ' ').indexOf(' ' + cls + ' ') >= 0;
            }catch(e){ return false; }
          }
          function sizeNear(aW, aH, rW, rH){
            if (rW <= 0 || rH <= 0) return true;
            var tolW = Math.max(8, Math.round(rW * 0.12));
            var tolH = Math.max(8, Math.round(rH * 0.12));
            return Math.abs(aW - rW) <= tolW && Math.abs(aH - rH) <= tolH;
          }
          function selectorMatches(el, rule){
            if (!rule || !rule.tag) return false;
            var tag = el.tagName ? el.tagName.toLowerCase() : '';
            if (rule.tag !== tag) return false;
            if (rule.id) return (el.id || '') === rule.id;
            if (rule.cls && !hasClass(el, rule.cls)) return false;
            return true;
          }
          function ruleMatches(el, rule){
            if (!selectorMatches(el, rule)) return false;
            if (rule.id) return true;
            if (rule.w > 0 && rule.h > 0){
              var r;
              try{ r = el.getBoundingClientRect(); }catch(e){ return false; }
              if (!sizeNear(Math.round(r.width), Math.round(r.height), rule.w, rule.h)) return false;
            }
            return true;
          }
          function hide(el){
            try{
              el.style.setProperty('opacity', '0', 'important');
              el.style.setProperty('pointer-events', 'none', 'important');
              el.setAttribute('data-hg-hidden', '1');
            }catch(e){}
          }
          function restoreEl(el){
            try{
              el.style.removeProperty('opacity');
              el.style.removeProperty('pointer-events');
              el.removeAttribute('data-hg-hidden');
            }catch(e){}
          }
          function apply(){
            try{
              if (!RULES.length || !PARSED.length) return;
              var root = document.body || document.documentElement;
              if (!root) return;
              var nodes = root.getElementsByTagName('*');
              for (var i = 0; i < nodes.length; i++){
                var el = nodes[i];
                if (el.getAttribute('data-hg-hidden')) continue;
                var hit = false;
                for (var j = 0; j < PARSED.length; j++){
                  if (ruleMatches(el, PARSED[j])){ hit = true; break; }
                }
                if (hit) hide(el);
              }
            }catch(e){}
          }
          function reconcile(){
            try{
              var hidden = document.querySelectorAll('[data-hg-hidden]');
              for (var i = 0; i < hidden.length; i++){
                var el = hidden[i];
                var still = false;
                for (var j = 0; j < PARSED.length; j++){
                  if (ruleMatches(el, PARSED[j])){ still = true; break; }
                }
                if (!still) restoreEl(el);
                else hide(el);
              }
            }catch(e){}
          }
          function setCurrentRules(list){
            RULES = list || [];
            PARSED = parseRules(RULES);
            var host = (location.hostname || '').toLowerCase();
            try{
              if (host) RULES_BY_HOST[host] = RULES.slice();
            }catch(e){}
            reconcile();
            apply();
            ensureObserver();
          }
          function refreshFromMap(){
            var host = (location.hostname || '');
            setCurrentRules(rulesForHost(host));
          }
          function scheduleApply(delay){
            try{
              clearTimeout(quickTimer);
              quickTimer = setTimeout(apply, delay || 60);
            }catch(e){}
          }
          function ensureObserver(){
            try{
              var target = document.documentElement || document.body;
              if (!target) return;
              if (!observer){
                observer = new MutationObserver(function(){
                  if (!RULES.length) return;
                  clearTimeout(timer);
                  timer = setTimeout(apply, 120);
                });
              }
              observer.disconnect();
              observer.observe(target, { childList: true, subtree: true,
                                         attributes: true, attributeFilter: ['class', 'id'] });
            }catch(e){}
          }
          function requestRules(){
            try{
              if (window.webkit && window.webkit.messageHandlers &&
                  window.webkit.messageHandlers.overlayRulesRequest){
                window.webkit.messageHandlers.overlayRulesRequest.postMessage(location.hostname || '');
              }
            }catch(e){}
          }

          function postToChildren(msg){
            try{
              var frames = window.frames;
              for (var i = 0; i < frames.length; i++){
                try{ frames[i].postMessage(msg, '*'); }catch(e){}
              }
            }catch(e){}
          }
          function restoreLocal(){
            try{
              var nodes = document.querySelectorAll('[data-hg-hidden]');
              for (var i = 0; i < nodes.length; i++){ restoreEl(nodes[i]); }
              if (observer){ observer.disconnect(); observer = null; }
            }catch(e){}
          }
          function setRulesForHostLocal(host, list){
            try{
              var h = String(host || '').toLowerCase();
              if (h) RULES_BY_HOST[h] = (list || []).slice();
              if (normHost(h) === normHost(location.hostname || '')){
                setCurrentRules(rulesForHost(location.hostname || ''));
              }
            }catch(e){}
          }
          function collectFixedList(){
            try{
              var out = [];
              var root = document.body || document.documentElement;
              if (!root) return out;
              var nodes = root.getElementsByTagName('*');
              for (var i = 0; i < nodes.length && out.length < 40; i++){
                var el = nodes[i];
                var st;
                try{ st = getComputedStyle(el); }catch(e){ continue; }
                if (!(st.position === 'fixed' || st.position === 'sticky')) continue;
                var r = el.getBoundingClientRect();
                if (r.width < 24 || r.height < 24) continue;
                var cls = (el.className && typeof el.className === 'string')
                          ? el.className.trim().split(/\\s+/)[0] : '';
                out.push({
                  sig: sig(el),
                  label: el.tagName.toLowerCase() + (cls ? ('.' + cls) : ''),
                  w: Math.round(r.width),
                  h: Math.round(r.height),
                  top: Math.round(r.top),
                  left: Math.round(r.left),
                  host: String(location.hostname || '').toLowerCase(),
                  frame: String(location.href || '')
                });
              }
              return out;
            }catch(e){ return []; }
          }
          function sendFixedList(id){
            try{
              if (!id) return;
              var payload = JSON.stringify({ id: String(id), items: collectFixedList() });
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.overlayFixedList){
                window.webkit.messageHandlers.overlayFixedList.postMessage(payload);
              }
            }catch(e){}
          }
          function elementNodesFromEvent(e){
            var nodes = [];
            try{
              if (e && typeof e.composedPath === 'function'){
                var path = e.composedPath();
                for (var i = 0; i < path.length && nodes.length < 8; i++){
                  var n = path[i];
                  if (n && n.nodeType === 1 && n.tagName) nodes.push(n);
                }
              }
            }catch(err){}
            if (!nodes.length){
              try{
                var el = e && e.target;
                if (el && el.nodeType === 3) el = el.parentElement;
                while (el && nodes.length < 8){
                  if (el.nodeType === 1 && el.tagName) nodes.push(el);
                  el = el.parentElement;
                }
              }catch(err){}
            }
            return nodes;
          }
          function buildPickChain(e){
            var nodes = elementNodesFromEvent(e);
            var chain = [];
            for (var i = 0; i < nodes.length && chain.length < 4; i++){
              var node = nodes[i];
              try{
                var cls = (node.className && typeof node.className === 'string')
                          ? node.className.trim().split(/\\s+/)[0] : '';
                var r = node.getBoundingClientRect();
                var shadow = false;
                try{
                  var root = node.getRootNode ? node.getRootNode() : null;
                  shadow = !!(root && root !== document && root.nodeType === 11);
                }catch(err){}
                chain.push({
                  sig: sig(node),
                  label: node.tagName.toLowerCase() + (cls ? ('.' + cls) : '') + (shadow ? '(Shadow)' : ''),
                  w: Math.round(r.width),
                  h: Math.round(r.height)
                });
              }catch(err){}
            }
            return chain;
          }
          var pickGateUntil = 0;
          function reportPick(e){
            if (!window.__hgOverlayPickOn) return;
            var now = Date.now();
            var duplicate = now < pickGateUntil;
            try{
              if (e && e.preventDefault) e.preventDefault();
              if (e && e.stopPropagation) e.stopPropagation();
              if (e && e.stopImmediatePropagation) e.stopImmediatePropagation();
            }catch(err){}
            if (duplicate) return;
            pickGateUntil = now + 450;
            var chain = buildPickChain(e);
            if (!chain.length) return;
            try{
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.overlayPick){
                window.webkit.messageHandlers.overlayPick.postMessage(JSON.stringify({
                  chain: chain,
                  frame: String(location.href || ''),
                  host: String(location.hostname || '').toLowerCase()
                }));
              }
            }catch(err){}
          }
          try{
            var pickOpts = { capture: true, passive: false };
            window.addEventListener('pointerdown', reportPick, pickOpts);
            window.addEventListener('touchstart', reportPick, pickOpts);
            window.addEventListener('mousedown', reportPick, pickOpts);
            window.addEventListener('click', reportPick, pickOpts);
          }catch(e){}

          // 对外接口
          window.__hgOverlayApply = function(extra){
            try{
              if (extra && RULES.indexOf(extra) < 0) RULES.push(extra);
              PARSED = parseRules(RULES);
              apply();
            }catch(e){}
            return 'ok';
          };
          window.__hgOverlaySetRules = function(list){
            try{
              var host = String(location.hostname || '').toLowerCase();
              var rules = list || [];
              setRulesForHostLocal(host, rules);
              postToChildren({ __hgOverlay: 'rulesForHost', host: host, rules: rules });
            }catch(e){}
            return 'ok';
          };
          window.__hgOverlaySetRulesForHost = function(host, list){
            try{
              var h = String(host || '').toLowerCase();
              var rules = list || [];
              setRulesForHostLocal(h, rules);
              postToChildren({ __hgOverlay: 'rulesForHost', host: h, rules: rules });
            }catch(e){}
            return 'ok';
          };
          window.__hgOverlayRestore = function(){
            restoreLocal();
            postToChildren({ __hgOverlay: 'restore' });
            return 'restored';
          };
          window.__hgSetPick = function(on){
            window.__hgOverlayPickOn = !!on;
            postToChildren({ __hgOverlay: 'pick', on: window.__hgOverlayPickOn });
            return window.__hgOverlayPickOn ? 'on' : 'off';
          };
          window.__hgOverlayListFixed = function(){
            return JSON.stringify(collectFixedList());
          };
          window.__hgOverlayRequestFixedList = function(id){
            try{
              sendFixedList(id);
              postToChildren({ __hgOverlay: 'listRequest', id: String(id || '') });
            }catch(e){}
            return 'ok';
          };
          try{
            window.addEventListener('message', function(ev){
              try{
                if (ev.source !== window.parent && ev.source !== window) return;
                var d = ev.data;
                if (!d || typeof d !== 'object' || !d.__hgOverlay) return;
                var kind = d.__hgOverlay;
                if (kind === 'pick'){
                  window.__hgOverlayPickOn = !!d.on;
                  postToChildren({ __hgOverlay: 'pick', on: window.__hgOverlayPickOn });
                } else if (kind === 'rulesForHost'){
                  setRulesForHostLocal(d.host, d.rules || []);
                  postToChildren({ __hgOverlay: 'rulesForHost', host: d.host, rules: d.rules || [] });
                } else if (kind === 'restore'){
                  restoreLocal();
                  postToChildren({ __hgOverlay: 'restore' });
                } else if (kind === 'listRequest'){
                  sendFixedList(d.id);
                  postToChildren({ __hgOverlay: 'listRequest', id: d.id });
                }
              }catch(e){}
            }, false);
          }catch(e){}

          // 初始化：立刻套用内嵌规则 + 向原生要最新规则 + 观察 DOM
          try{ refreshFromMap(); }catch(e){}
          requestRules();
          try{ ensureObserver(); }catch(e){}
          if (document.readyState === 'loading'){
            document.addEventListener('DOMContentLoaded', function(){
              ensureObserver();
              apply();
              requestRules();
              scheduleApply(150);
            });
          } else {
            ensureObserver();
            apply();
            requestRules();
          }
          window.addEventListener('load', function(){
            ensureObserver();
            apply();
            requestRules();
          });
          window.addEventListener('resize', function(){ scheduleApply(120); });
          window.addEventListener('orientationchange', function(){ scheduleApply(150); });
          try{
            var origPush = history.pushState;
            var origReplace = history.replaceState;
            var onUrlChange = function(){
              setTimeout(function(){
                refreshFromMap();
                requestRules();
                scheduleApply(80);
              }, 60);
            };
            history.pushState = function(){
              origPush.apply(history, arguments);
              onUrlChange();
            };
            history.replaceState = function(){
              origReplace.apply(history, arguments);
              onUrlChange();
            };
            window.addEventListener('popstate', onUrlChange);
            window.addEventListener('hashchange', onUrlChange);
          }catch(e){}
          var retries = [150, 400, 900, 1800];
          for (var ri = 0; ri < retries.length; ri++){
            setTimeout(function(){
              ensureObserver();
              if (RULES.length) apply();
            }, retries[ri]);
          }
        })();
        """
    }
}
