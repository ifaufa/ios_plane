import Foundation

/// 点选屏蔽脚本：始终按"本站规则"隐藏元素；点选开关只控制是否拦截点击
enum BrowserOverlayBlocker {
    static func script(rules: [String]) -> String {
        let ruleJSON: String = {
            guard let data = try? JSONSerialization.data(withJSONObject: rules),
                  let text = String(data: data, encoding: .utf8) else { return "[]" }
            return text
        }()
        return """
        (function(){
          var RULES = \(ruleJSON);
          function sig(el){
            try{
              var r = el.getBoundingClientRect();
              var cls = (el.className && typeof el.className === 'string') ? el.className.trim().split(/\\s+/)[0] : '';
              return el.tagName.toLowerCase() + (cls ? ('.' + cls) : '') + '|' +
                     Math.round(r.width) + 'x' + Math.round(r.height);
            }catch(e){ return ''; }
          }
          function hide(el){
            try{
              el.style.setProperty('opacity', '0', 'important');
              el.style.setProperty('pointer-events', 'none', 'important');
              el.setAttribute('data-hg-hidden', '1');
            }catch(e){}
          }
          function apply(){
            if (!RULES.length) return;
            var nodes = document.querySelectorAll('body *');
            var limit = Math.min(nodes.length, 2400);
            for (var i = 0; i < limit; i++){
              var el = nodes[i];
              if (el.getAttribute('data-hg-hidden')) continue;
              var s = sig(el);
              if (s && RULES.indexOf(s) >= 0) hide(el);
            }
          }
          var observer = null;
          function startObserver(){
            try{
              observer = new MutationObserver(function(){
                clearTimeout(window.__hgOverlayTimer);
                window.__hgOverlayTimer = setTimeout(apply, 400);
              });
              observer.observe(document.documentElement, { childList: true, subtree: true });
            }catch(e){}
          }
          apply();
          startObserver();

          window.__hgOverlayRestore = function(){
            try{
              var nodes = document.querySelectorAll('[data-hg-hidden]');
              for (var i = 0; i < nodes.length; i++){
                nodes[i].style.removeProperty('opacity');
                nodes[i].style.removeProperty('pointer-events');
                nodes[i].removeAttribute('data-hg-hidden');
              }
              if (observer){ observer.disconnect(); observer = null; }
            }catch(e){}
            return 'restored';
          };
          window.__hgOverlayApply = function(extra){
            try{
              if (extra && RULES.indexOf(extra) < 0) RULES.push(extra);
              apply();
            }catch(e){}
            return 'ok';
          };
          window.__hgOverlaySetRules = function(list){
            try{
              RULES = list || [];
              var nodes = document.querySelectorAll('[data-hg-hidden]');
              for (var i = 0; i < nodes.length; i++){
                nodes[i].style.removeProperty('opacity');
                nodes[i].style.removeProperty('pointer-events');
                nodes[i].removeAttribute('data-hg-hidden');
              }
              apply();
              startObserver();
            }catch(e){}
            return 'ok';
          };
          window.__hgSetPick = function(on){
            window.__hgPickOn = !!on;
            return window.__hgPickOn ? 'on' : 'off';
          };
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
        })();
        """
    }
}
