import Foundation

/// The single self-contained page served to viewers. No external resources.
enum RemoteScreenViewerPage {
    static let html = #"""
<!doctype html>
<html lang="en"><head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover">
<title>MacMaster Remote Screen</title>
<style>
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;height:100%;background:#111;color:#e8e8e8;font:13px -apple-system,BlinkMacSystemFont,"Helvetica Neue",sans-serif;overflow:hidden}
#login{position:fixed;inset:0;display:flex;align-items:center;justify-content:center;flex-direction:column;gap:12px;padding:24px;text-align:center}
#login h1{font-size:15px;font-weight:600;margin:0}
#login p{margin:0;color:#999;max-width:300px;line-height:1.4}
#pin{width:200px;font:600 24px ui-monospace,Menlo,monospace;letter-spacing:.3em;text-align:center;padding:10px;background:#1c1c1c;color:#fff;border:1px solid #333;border-radius:8px;outline:none}
#pin:focus{border-color:#777}
button{font:inherit;color:#e8e8e8;background:#262626;border:1px solid #3a3a3a;border-radius:6px;padding:6px 12px;cursor:pointer}
button:active{background:#333}
button.primary{background:#e8e8e8;color:#111;border-color:#e8e8e8;font-weight:600}
#msg{min-height:16px;color:#bbb}
#app{display:none;position:fixed;inset:0;flex-direction:column}
#bar{display:flex;align-items:center;gap:6px;padding:6px 8px;background:#181818;border-bottom:1px solid #2a2a2a;flex:none;overflow-x:auto;white-space:nowrap}
#bar .sp{flex:1}
#stats{color:#8a8a8a;font:11px ui-monospace,Menlo,monospace}
#stage{flex:1;overflow:auto;display:flex;background:#000;-webkit-overflow-scrolling:touch}
#stage.fit{align-items:center;justify-content:center;overflow:hidden}
#screen{display:block;touch-action:none;cursor:default;user-select:none;-webkit-user-select:none}
#stage.fit #screen{max-width:100%;max-height:100%}
#stage.actual #screen{touch-action:auto;margin:0}
#menu{position:absolute;top:40px;right:8px;background:#1e1e1e;border:1px solid #3a3a3a;border-radius:8px;padding:4px;display:none;z-index:5;min-width:170px}
#menu button{display:block;width:100%;text-align:left;background:none;border:0;padding:8px 10px}
#kb{position:fixed;left:-100px;top:0;width:10px;height:10px;opacity:0}
.dot{display:inline-block;width:7px;height:7px;border-radius:50%;background:#555;margin-right:6px}
.dot.on{background:#e5484d}
</style></head><body>
<div id="login">
  <h1>Remote Screen</h1>
  <p>Enter the 6-digit PIN shown in MacMaster on the Mac.</p>
  <input id="pin" inputmode="numeric" pattern="[0-9]*" maxlength="6" autocomplete="off" placeholder="------">
  <button class="primary" id="go">Connect</button>
  <div id="msg"></div>
  <p style="font-size:11px">Not encrypted. Use only on a network you trust.</p>
</div>
<div id="app">
  <div id="bar">
    <span id="state"><span class="dot"></span>Connected</span>
    <button id="fit">1:1</button>
    <button id="kbbtn">Keyboard</button>
    <button id="mbtn">Shortcuts</button>
    <button id="disc">Disconnect</button>
    <span class="sp"></span>
    <span id="stats"></span>
  </div>
  <div id="menu"></div>
  <div id="stage" class="fit"><canvas id="screen" width="16" height="9"></canvas></div>
  <textarea id="kb" autocapitalize="off" autocorrect="off" spellcheck="false"></textarea>
</div>
<script>
(function(){
var $=function(i){return document.getElementById(i)};
var ws=null,ctl=false,connected=false,lastAct=0;
var screen=$('screen'),ctx=screen.getContext('2d'),stage=$('stage');
var frames=0,bytes=0,fpsTxt='0 fps',kbTxt='0 KB/s',lat='-';
function msg(t){$('msg').textContent=t}
function send(o){if(ws&&ws.readyState===1)ws.send(JSON.stringify(o))}

function connect(){
  var pin=$('pin').value.trim();
  if(!/^[0-9]{6}$/.test(pin)){msg('Enter the 6-digit PIN.');return}
  msg('Connecting...');
  ws=new WebSocket('ws://'+location.host+'/ws');
  ws.binaryType='arraybuffer';
  ws.onopen=function(){send({t:'auth',pin:pin})};
  ws.onmessage=onMsg;
  ws.onclose=function(){
    if(connected){connected=false;$('app').style.display='none';$('login').style.display='flex';if(!$('msg').textContent||$('msg').textContent==='Connecting...')msg('Disconnected.')}
    else if($('msg').textContent==='Connecting...')msg('Could not connect.');
  };
}
function onMsg(e){
  if(typeof e.data!=='string'){
    bytes+=e.data.byteLength;frames++;
    createImageBitmap(new Blob([e.data],{type:'image/jpeg'})).then(function(b){
      if(screen.width!==b.width||screen.height!==b.height){screen.width=b.width;screen.height=b.height}
      ctx.drawImage(b,0,0);b.close&&b.close();
    });return;
  }
  var m;try{m=JSON.parse(e.data)}catch(x){return}
  switch(m.t){
    case 'auth':
      if(m.ok){connected=true;ctl=!!m.ctl;$('login').style.display='none';$('app').style.display='flex';setCtl()}
      else msg('Wrong PIN. '+m.left+' tries left.');
      break;
    case 'wait':msg('Waiting for approval on the Mac...');break;
    case 'denied':msg('The Mac denied this connection.');break;
    case 'busy':msg('Another viewer is connected.');break;
    case 'locked':msg('Too many wrong PINs. Try again in '+m.secs+' s.');break;
    case 'bye':msg(m.reason||'Disconnected.');break;
    case 'ctl':ctl=!!m.on;setCtl();break;
    case 'ping':send({t:'pong',ts:m.ts});break;
    case 'echo':lat=Math.round(performance.now()-m.ts)+' ms';break;
  }
}
function setCtl(){$('state').innerHTML='<span class="dot on"></span>'+(ctl?'Control on':'View only')}
$('go').onclick=connect;
$('pin').addEventListener('keydown',function(e){if(e.key==='Enter')connect()});
$('disc').onclick=function(){if(ws)ws.close()};

// Latency: round trip of a small echo message.
setInterval(function(){send({t:'echo',ts:performance.now()})},2000);
var t0=performance.now();
setInterval(function(){
  var dt=(performance.now()-t0)/1000;t0=performance.now();
  fpsTxt=Math.round(frames/dt)+' fps';kbTxt=Math.round(bytes/1024/dt)+' KB/s';frames=0;bytes=0;
  $('stats').textContent=fpsTxt+'  '+kbTxt+'  '+lat;
},1000);

// Layout
var fit=true;
$('fit').onclick=function(){fit=!fit;stage.className=fit?'fit':'actual';$('fit').textContent=fit?'1:1':'Fit'};

// Helpers
function norm(cx,cy){var r=screen.getBoundingClientRect();return {x:Math.min(1,Math.max(0,(cx-r.left)/r.width)),y:Math.min(1,Math.max(0,(cy-r.top)/r.height))}}
function mods(e){return (e.shiftKey?1:0)|(e.ctrlKey?2:0)|(e.altKey?4:0)|(e.metaKey?8:0)}
function act(){var n=Date.now();if(n-lastAct>5000){lastAct=n;send({t:'act'})}}
var pending=null,raf=false;
function sendMove(p,m){pending={t:'mm',x:p.x,y:p.y,m:m};if(!raf){raf=true;requestAnimationFrame(function(){raf=false;if(pending){send(pending);pending=null}})}}

// Desktop mouse
screen.addEventListener('mousemove',function(e){act();if(ctl)sendMove(norm(e.clientX,e.clientY),mods(e))});
screen.addEventListener('mousedown',function(e){act();if(!ctl)return;e.preventDefault();var p=norm(e.clientX,e.clientY);send({t:'md',b:e.button===2?2:0,x:p.x,y:p.y,c:e.detail||1,m:mods(e)})});
window.addEventListener('mouseup',function(e){act();if(!ctl)return;var p=norm(e.clientX,e.clientY);send({t:'mu',b:e.button===2?2:0,x:p.x,y:p.y,m:mods(e)})});
screen.addEventListener('contextmenu',function(e){e.preventDefault()});
screen.addEventListener('wheel',function(e){act();if(!ctl)return;e.preventDefault();var k=e.deltaMode===1?16:1;send({t:'sc',dx:-e.deltaX*k,dy:-e.deltaY*k,m:mods(e)})},{passive:false});

// Touch: tap = click, drag = drag, two fingers = scroll, long press = right click. In 1:1 mode one finger pans.
var T=null;
function tp(t){return {x:t.clientX,y:t.clientY}}
screen.addEventListener('touchstart',function(e){
  act();
  if(e.touches.length===2){
    if(T&&T.timer)clearTimeout(T.timer);
    if(T&&T.dragging){var q=norm(T.last.x,T.last.y);send({t:'mu',b:0,x:q.x,y:q.y})}
    T={scroll:true,last:{x:(e.touches[0].clientX+e.touches[1].clientX)/2,y:(e.touches[0].clientY+e.touches[1].clientY)/2}};
    e.preventDefault();return;
  }
  if(e.touches.length!==1)return;
  var s=tp(e.touches[0]);
  T={start:s,last:s,moved:false,dragging:false,rclick:false};
  T.timer=setTimeout(function(){
    if(T&&!T.moved&&ctl){T.rclick=true;var p=norm(s.x,s.y);send({t:'mm',x:p.x,y:p.y});send({t:'md',b:2,x:p.x,y:p.y,c:1});send({t:'mu',b:2,x:p.x,y:p.y});if(navigator.vibrate)navigator.vibrate(15)}
  },550);
},{passive:false});
screen.addEventListener('touchmove',function(e){
  if(!T)return;
  if(T.scroll&&e.touches.length>=2){
    e.preventDefault();
    var c={x:(e.touches[0].clientX+e.touches[1].clientX)/2,y:(e.touches[0].clientY+e.touches[1].clientY)/2};
    if(ctl)send({t:'sc',dx:(c.x-T.last.x)*1.5,dy:(c.y-T.last.y)*1.5});
    T.last=c;return;
  }
  if(T.scroll||e.touches.length!==1)return;
  var s=tp(e.touches[0]);
  if(!T.moved&&Math.hypot(s.x-T.start.x,s.y-T.start.y)>8){T.moved=true;clearTimeout(T.timer)}
  if(!T.moved)return;
  if(!fit)return; // 1:1: let the page pan
  e.preventDefault();
  if(!ctl)return;
  if(!T.dragging){T.dragging=true;var a=norm(T.start.x,T.start.y);send({t:'mm',x:a.x,y:a.y});send({t:'md',b:0,x:a.x,y:a.y,c:1})}
  var p=norm(s.x,s.y);sendMove(p,0);T.last=s;
},{passive:false});
screen.addEventListener('touchend',function(e){
  if(!T)return;
  clearTimeout(T.timer);
  var t=T;
  if(e.touches.length>0&&t.scroll)return;
  T=null;
  if(t.scroll)return;
  if(t.dragging){var q=norm(t.last.x,t.last.y);send({t:'mu',b:0,x:q.x,y:q.y});return}
  if(!t.moved&&!t.rclick&&ctl){var p=norm(t.start.x,t.start.y);send({t:'mm',x:p.x,y:p.y});send({t:'md',b:0,x:p.x,y:p.y,c:1});send({t:'mu',b:0,x:p.x,y:p.y})}
});

// Keyboard (desktop physical keys)
var kb=$('kb');
window.addEventListener('keydown',function(e){
  if(!connected||document.activeElement===kb||document.activeElement===$('pin'))return;
  act();if(!ctl)return;
  if(e.key==='Meta'||e.key==='Control'||e.key==='Alt'||e.key==='Shift')return;
  e.preventDefault();
  var m=mods(e);
  if(e.key.length===1&&!(m&10))send({t:'txt',s:e.key,m:m});
  else send({t:'k',d:1,code:e.code,key:e.key,m:m});
});
window.addEventListener('keyup',function(e){
  if(!connected||!ctl||document.activeElement===kb)return;
  if(e.key.length===1&&!(mods(e)&10))return;
  send({t:'k',d:0,code:e.code,key:e.key,m:mods(e)});
});
// Keyboard (mobile soft keyboard)
$('kbbtn').onclick=function(){kb.value='';kb.focus()};
kb.addEventListener('beforeinput',function(e){
  act();if(!ctl)return;
  var it=e.inputType;
  if(it==='insertText'&&e.data){send({t:'txt',s:e.data,m:0})}
  else if(it==='insertLineBreak'||it==='insertParagraph'){send({t:'k',d:1,code:'Enter',m:0});send({t:'k',d:0,code:'Enter',m:0})}
  else if(it==='deleteContentBackward'){send({t:'k',d:1,code:'Backspace',m:0});send({t:'k',d:0,code:'Backspace',m:0})}
  else if(it==='insertCompositionText'||it==='insertFromComposition'){return}
  e.preventDefault();
});
kb.addEventListener('compositionend',function(e){if(ctl&&e.data)send({t:'txt',s:e.data,m:0});kb.value=''});

// Shortcuts menu
var items=[['Cmd+Tab','Tab',8],['Cmd+Space','Space',8],['Mission Control','MissionControl',0],['Escape','Escape',0],['Cmd+Q','KeyQ',8],['Cmd+W','KeyW',8],['Cmd+C','KeyC',8],['Cmd+V','KeyV',8],['Cmd+Z','KeyZ',8],['Cmd+Ctrl+Q (lock)','KeyQ',10]];
var menu=$('menu');
items.forEach(function(it){var b=document.createElement('button');b.textContent=it[0];b.onclick=function(){menu.style.display='none';if(!ctl)return;send({t:'k',d:1,code:it[1],m:it[2]});send({t:'k',d:0,code:it[1],m:it[2]})};menu.appendChild(b)});
$('mbtn').onclick=function(e){e.stopPropagation();menu.style.display=menu.style.display==='block'?'none':'block'};
document.addEventListener('click',function(){menu.style.display='none'});
})();
</script></body></html>
"""#
}
