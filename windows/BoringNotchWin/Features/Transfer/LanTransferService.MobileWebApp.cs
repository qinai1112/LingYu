using System;
using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed partial class LanTransferService
    {
        private const string MobileWebHtml = """
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no"/>
<title>灵屿快传</title>
<style>
  :root{--bg:#0b0c10;--card:#151821;--accent:#38bdf8;--text:#f3f4f6;--muted:#9ca3af;--danger:#ef4444;}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif;padding:14px;max-width:560px;margin:auto}
  .hdr{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
  .title{font-size:18px;font-weight:700}
  .badge{font-size:12px;color:var(--accent);background:rgba(56,189,248,.14);padding:4px 10px;border-radius:999px}
  .card{background:var(--card);border:1px solid rgba(255,255,255,.08);border-radius:14px;padding:12px;margin-bottom:12px}
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;background:var(--accent);color:#03131d;border:none;border-radius:10px;padding:10px 14px;font-weight:700;font-size:14px;cursor:pointer;width:100%}
  .btn-cancel{background:rgba(239,68,68,.2);color:#fca5a5;width:auto;padding:6px 12px;font-size:12px}
  .btn:disabled{opacity:.5}
  textarea{width:100%;min-height:66px;background:#0f1117;color:var(--text);border:1px solid rgba(255,255,255,.12);border-radius:10px;padding:10px;font-size:14px;resize:vertical}
  .row{display:flex;gap:8px;margin-top:8px;align-items:center}
  .prog{height:6px;background:rgba(255,255,255,.1);border-radius:99px;overflow:hidden;margin-top:8px;display:none}
  .prog>div{height:100%;background:var(--accent);width:0%;transition:width .1s}
  .item{display:flex;justify-content:space-between;align-items:center;gap:10px;padding:10px 0;border-bottom:1px solid rgba(255,255,255,.07)}
  .item:last-child{border-bottom:none}
  .thumb{width:42px;height:42px;object-fit:cover;border-radius:8px;flex-shrink:0;background:#1f2430}
  .info{flex:1;min-width:0}
  .info-title{word-break:break-all;font-size:13.5px}
  .meta{font-size:12px;color:var(--muted)}
  .dl{background:rgba(255,255,255,.12);color:#fff;text-decoration:none;padding:6px 10px;border-radius:8px;font-size:12px;white-space:nowrap;border:none;cursor:pointer}
</style>
</head>
<body>
  <div class="hdr">
    <div class="title">灵屿快传</div>
    <div class="badge" id="devName">连接中…</div>
  </div>
  <div class="card">
    <input type="file" id="fileInput" multiple style="display:none"/>
    <button class="btn" id="pickBtn">选择照片 / 视频 / 文件发送到电脑</button>
    <div class="prog" id="progBox"><div id="progBar"></div></div>
    <div class="row" style="justify-content:space-between">
      <div class="meta" id="uploadStatus">原图原画质局域网直传，不压缩</div>
      <button class="btn btn-cancel" id="cancelBtn" style="display:none">取消</button>
    </div>
  </div>
  <div class="card">
    <textarea id="txtInput" placeholder="输入文字或链接发送到电脑…"></textarea>
    <div class="row"><button class="btn" id="sendTxtBtn">发送文字</button></div>
  </div>
  <div class="card">
    <div style="font-weight:600;margin-bottom:6px">收发记录</div>
    <div id="list" class="meta">暂无记录</div>
  </div>
<script>
let rev=-1, activeXhr=null, cancelBatch=false;
const fileInput=document.getElementById('fileInput');
const cancelBtn=document.getElementById('cancelBtn');
document.getElementById('pickBtn').onclick=()=>fileInput.click();
cancelBtn.onclick=()=>{cancelBatch=true; if(activeXhr){try{activeXhr.abort();}catch{}}};

function copyText(text, btn){
  const done=()=>{const old=btn.textContent; btn.textContent='已复制'; setTimeout(()=>btn.textContent=old,1200);};
  if(navigator.clipboard&&navigator.clipboard.writeText){
    navigator.clipboard.writeText(text).then(done).catch(()=>fallbackCopy(text,done));
  }else{fallbackCopy(text,done);}
}
function fallbackCopy(text, done){
  const ta=document.createElement('textarea');
  ta.value=text; ta.style.position='fixed'; ta.style.opacity='0';
  document.body.appendChild(ta); ta.select();
  try{document.execCommand('copy'); done();}catch{}
  document.body.removeChild(ta);
}

fileInput.onchange=async()=>{
  const files=[...fileInput.files]; if(!files.length) return;
  const box=document.getElementById('progBox'), bar=document.getElementById('progBar'), st=document.getElementById('uploadStatus');
  box.style.display='block'; cancelBtn.style.display='inline-flex'; cancelBatch=false;
  let okCount=0, failCount=0;
  for(let i=0;i<files.length;i++){
    if(cancelBatch) break;
    const f=files[i]; st.textContent=`正在发送 (${i+1}/${files.length})：${f.name}`; bar.style.width='0%';
    await new Promise((resolve)=>{
      const xhr=new XMLHttpRequest(); activeXhr=xhr;
      xhr.open('POST','/api/upload?name='+encodeURIComponent(f.name));
      xhr.upload.onprogress=e=>{if(e.lengthComputable) bar.style.width=Math.round(e.loaded*100/e.total)+'%';};
      xhr.onload=()=>{if(xhr.status>=200&&xhr.status<300) okCount++; else failCount++; resolve();};
      xhr.onerror=()=>{failCount++; resolve();};
      xhr.onabort=()=>{resolve();};
      xhr.send(f);
    });
    activeXhr=null;
  }
  cancelBtn.style.display='none';
  if(cancelBatch) st.textContent=`已取消（已发送 ${okCount} 个）`;
  else if(failCount>0) st.textContent=`完成：成功 ${okCount} 个，失败 ${failCount} 个`;
  else { st.textContent=`发送完成（共 ${okCount} 个文件）`; bar.style.width='100%'; }
  fileInput.value=''; poll();
};

document.getElementById('sendTxtBtn').onclick=async()=>{
  const el=document.getElementById('txtInput'), t=el.value.trim(); if(!t) return;
  const r=await fetch('/api/text',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({text:t})});
  if(r.ok){el.value=''; poll();}
};

function fmtSize(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';if(b<1073741824)return (b/1048576).toFixed(2)+' MB';return (b/1073741824).toFixed(2)+' GB';}

async function poll(){
  if(document.hidden) return;
  try{
    const r=await fetch('/api/state?rev='+rev);
    if(!r.ok) return;
    const d=await r.json();
    if(d.unchanged) return; rev=d.revision;
    document.getElementById('devName').textContent=d.deviceName||'电脑';
    const list=document.getElementById('list');
    list.textContent='';
    if(!d.items||!d.items.length){
      const empty=document.createElement('div'); empty.className='meta'; empty.textContent='暂无记录';
      list.appendChild(empty); return;
    }
    for(const it of d.items){
      const row=document.createElement('div'); row.className='item';
      if(it.kind==='sharedFile'&&it.isImage){
        const img=document.createElement('img'); img.className='thumb';
        img.src='/api/preview/'+encodeURIComponent(it.id); img.loading='lazy';
        row.appendChild(img);
      }
      const info=document.createElement('div'); info.className='info';
      const title=document.createElement('div'); title.className='info-title';
      title.textContent=(it.kind==='sharedFile'||it.kind==='receivedFile')?(it.title||''):(it.text||it.title||'');
      info.appendChild(title);
      if(it.kind==='sharedFile'||it.kind==='receivedFile'){
        const meta=document.createElement('div'); meta.className='meta';
        meta.textContent=fmtSize(it.fileSize||0)+(it.kind==='receivedFile'?' · 已收到':' · 可下载');
        info.appendChild(meta);
      }
      row.appendChild(info);
      if(it.kind==='sharedFile'){
        const a=document.createElement('a'); a.className='dl';
        a.href='/api/download/'+encodeURIComponent(it.id); a.textContent='下载';
        row.appendChild(a);
      }else if(it.kind!=='receivedFile'){
        const btn=document.createElement('button'); btn.className='dl'; btn.textContent='复制';
        const txt=it.text||it.title||'';
        btn.addEventListener('click',()=>copyText(txt,btn));
        row.appendChild(btn);
      }
      list.appendChild(row);
    }
  }catch{}
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden) poll();});
poll(); setInterval(poll, 1800);
</script>
</body>
</html>
""";
    }
}
