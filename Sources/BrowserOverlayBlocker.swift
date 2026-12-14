import Foundation

/// 页面悬浮窗屏蔽（全局生效）
/// 0 关 / 1 智能（含关闭 X） / 2 严格（另含无交互的贴边层） / 3 自选（点选记录）
enum BrowserOverlayBlocker {
    static func script(mode: Int, selectors: [String]) -> String {
        guard mode > 0 else { return "" }
        let selectorJSON: String = {
            guard let data = try? JSONSerialization.data(withJSONObject: selectors),
                  let text = String(data: data, encoding: .utf8) else { return "[]" }
            return text
        }()
        return """
        (function(){
          var MODE = \(mode);
          var PICKED = \(selectorJSON);
          var MENU_RE = /(menu|dropdown|popover|submenu|tooltip|select|option|picker|action-sheet|context|drawer|sidebar|navbar|tabbar)/i;
          var observer = null;

          function classText(el){
            var c = (el.className && typeof el.className === 'string') ? el.className : '';
            return c + ' ' + (el.id || '');
          }
          function sig(el){
            try{
              var r = el.getBoundingClientRect();
              var cls = (el.className && typeof el.className === 'string') ? el.className.trim().split(/\\s+/)[0] : '';
              return el.tagName.toLowerCase() + (cls ? ('.' + cls) : '') + '|' +
                     Math.round(r.width) + 'x' + Math.round(r.height);
            }catch(e){ return ''; }
          }
          function menuish(el){
            var node = el;
            for (var i = 0; i < 4 && node; i++){
              var role = (node.getAttribute && node.getAttribute('role')) || '';
              if (/menu|listbox|option|tooltip|dialog|alertdialog/i.test(role)) return true;
              if (MENU_RE.test(classText(node))) return true;
              node = node.parentElement;
            }
            return false;
          }
          function interactiveCount(el){
            try{
              return el.querySelectorAll('a[href],button,input,select,textarea,[role="button"]').length;
            }catch(e){ return 99; }
          }
          function coversCenter(r){
            var vw = window.innerWidth, vh = window.innerHeight;
            var cx = vw / 2, cy = vh / 2;
            return (r.left <= cx && r.right >= cx && r.top <= cy && r.bottom >= cy);
          }
          function hasClose(el){
            try{
              var nodes = el.querySelectorAll('*');
              var limit = Math.min(nodes.length, 90);
              for (var i = 0; i < limit; i++){
                var n = nodes[i];
                var t = (n.textContent || '').trim();
                var cls = classText(n);
                var aria = n.getAttribute ? (n.getAttribute('aria-label') || '') : '';
                var isText = (t === '×' || t === '✕' || t === '✖' || t === '╳' ||
                              t.toLowerCase() === 'x' || t === '关闭' || t.toLowerCase() === 'close');
                var isClass = /close|dismiss|guanbi/i.test(cls) || /关闭/i.test(aria);
                if (!isText && !isClass) continue;
                var nr = n.getBoundingClientRect();
                if (nr.width > 52 || nr.height > 52) continue;
                return true;
              }
            }catch(e){}
            return false;
          }
          function hide(el){
            try{
              el.style.setProperty('opacity', '0', 'important');
              el.style.setProperty('pointer-events', 'none', 'important');
              el.setAttribute('data-hg-hidden', '1');
            }catch(e){}
          }
          function apply(){
            var vw = window.innerWidth, vh = window.innerHeight;
            var nodes = document.querySelectorAll('div,section,aside,ins,a,button,span');
            var limit = Math.min(nodes.length, 1600);
            var hiddenCount = 0, skipped = 0;
            for (var i = 0; i < limit; i++){
              var el = nodes[i];
              if (el.getAttribute('data-hg-hidden')) continue;
              var s = sig(el);
              if (s && PICKED.indexOf(s) >= 0){ hide(el); hiddenCount++; continue; }
              if (MODE === 3) continue;
              var style;
              try{ style = getComputedStyle(el); }catch(e){ continue; }
              if (!(style.position === 'fixed' || style.position === 'sticky')) continue;
              if (menuish(el)){ skipped++; continue; }
              var r = el.getBoundingClientRect();
              if (r.width < 24 || r.height < 24) continue;
              var area = (r.width * r.height) / Math.max(1, vw * vh);
              if (coversCenter(r)){ skipped++; continue; }
              var ic = interactiveCount(el);
              var hasX = hasClose(el);
              var z = parseInt(style.zIndex) || 0;
              var hit = false;
              if (MODE === 1){
                hit = (area < 0.25) && hasX && (ic <= 1) && (z >= 100);
              } else {
                hit = (area < 0.35) && hasX && (ic <= 1) && (z >= 100);
                if (!hit && area < 0.35 && ic === 0 && z >= 100) hit = true;
              }
              if (hit){ hide(el); hiddenCount++; }
            }
            if (hiddenCount > 0 || skipped > 0){
              try{ console.log('[hg-overlay] hidden=' + hiddenCount + ' skipped=' + skipped); }catch(e){}
            }
          }
          window.__hgOverlayRestore = function(){
            try{
              var nodes = document.querySelectorAll('[data-hg-hidden]');
              for (var i = 0; i < nodes.length; i++){
                nodes[i].style.removeProperty('opacity');
                nodes[i].style.removeProperty('pointer-events');
                nodes[i].removeAttribute('data-hg-hidden');
              }
              if (observer) { observer.disconnect(); observer = null; }
            }catch(e){}
            return 'restored';
          };
          apply();
          var timer = null;
          try{
            observer = new MutationObserver(function(){
              clearTimeout(timer);
              timer = setTimeout(apply, 400);
            });
            observer.observe(document.documentElement, { childList: true, subtree: true });
          }catch(e){}
          window.__hgRestore = window.__hgOverlayRestore;
          if (MODE === 3){
            document.addEventListener('click', function(e){
              if (!window.__hgPickOn) return;
              var el = e.target;
              if (!el) return;
              e.preventDefault();
              e.stopPropagation();
              var s = sig(el);
              if (s && window.webkit && window.webkit.messageHandlers.overlayPick){
                window.webkit.messageHandlers.overlayPick.postMessage(s);
              }
              hide(el);
            }, true);
            window.__hgPickOn = true;
          }
        })();
        """
    }
}
