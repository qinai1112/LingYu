import CryptoKit
import Darwin
import Foundation
import Network
import Security
import UniformTypeIdentifiers

extension LanTransferServer {
    // MARK: - Embedded Mobile Web App (Zero-Install, iOS / Android / Desktop)

    static let mobileWebHTML: String = """
<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no">
<title>灵屿快传</title>
<style>
  :root {
    --bg: #0b0d12;
    --card: #151821;
    --card-2: #1c202c;
    --border: rgba(255,255,255,0.09);
    --text: #f3f5f8;
    --muted: #8b95a7;
    --accent: #3b82f6;
    --accent-2: #2563eb;
    --green: #22c55e;
    --purple: #a855f7;
    --danger: #ef4444;
  }
  * { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
  body {
    margin: 0;
    padding: 16px 14px 36px;
    background: var(--bg);
    color: var(--text);
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif;
    line-height: 1.45;
  }
  .wrap { max-width: 560px; margin: 0 auto; }
  .header {
    display: flex;
    align-items: center;
    justify-content: space-between;
    margin-bottom: 14px;
    padding: 2px 4px;
  }
  .title-box { display: flex; align-items: center; gap: 8px; }
  .dot {
    width: 9px; height: 9px; border-radius: 50%;
    background: var(--green);
    box-shadow: 0 0 10px rgba(34,197,94,0.75);
  }
  .dot.offline { background: var(--danger); box-shadow: none; }
  h1 { font-size: 18px; font-weight: 700; margin: 0; letter-spacing: -0.2px; }
  .dev-badge {
    font-size: 12px; color: var(--muted);
    background: var(--card); border: 1px solid var(--border);
    padding: 4px 10px; border-radius: 999px;
  }
  .card {
    background: var(--card);
    border: 1px solid var(--border);
    border-radius: 16px;
    padding: 14px;
    margin-bottom: 14px;
  }
  .card-title {
    font-size: 13px; font-weight: 600; color: var(--muted);
    margin: 0 0 10px;
    display: flex; align-items: center; justify-content: space-between;
  }
  .upload-btn {
    display: flex; flex-direction: column; align-items: center; justify-content: center;
    width: 100%; padding: 20px 14px;
    border: 1.5px dashed rgba(59,130,246,0.55);
    border-radius: 14px;
    background: rgba(59,130,246,0.10);
    color: var(--text);
    cursor: pointer;
    transition: transform .12s, background .15s;
  }
  .upload-btn:active { transform: scale(0.985); background: rgba(59,130,246,0.18); }
  .upload-btn .big { font-size: 16px; font-weight: 600; margin-top: 4px; }
  .upload-btn .sub { font-size: 12px; color: var(--muted); margin-top: 3px; }
  .progress-box {
    display: none;
    margin-top: 12px;
    padding: 11px 12px;
    border-radius: 12px;
    background: var(--card-2);
    border: 1px solid rgba(59,130,246,0.35);
  }
  .progress-top {
    display: flex; justify-content: space-between; align-items: center; gap: 8px;
    font-size: 12.5px; margin-bottom: 7px;
  }
  .progress-name { overflow: hidden; text-overflow: ellipsis; white-space: nowrap; font-weight: 600; }
  .progress-pct { color: #60a5fa; font-weight: 700; font-variant-numeric: tabular-nums; flex-shrink: 0; }
  .bar-bg { height: 7px; border-radius: 999px; background: rgba(255,255,255,0.12); overflow: hidden; }
  .bar-fill { height: 100%; width: 0%; background: linear-gradient(90deg, #3b82f6, #60a5fa); transition: width .12s linear; }
  .progress-foot {
    display: flex; justify-content: space-between; align-items: center;
    margin-top: 7px; font-size: 11.5px; color: var(--muted);
  }
  .cancel-btn {
    border: none; background: rgba(239,68,68,0.16); color: #f87171;
    padding: 4px 10px; border-radius: 999px; font-size: 11.5px; font-weight: 600; cursor: pointer;
  }
  .text-row { display: flex; gap: 8px; margin-top: 12px; align-items: stretch; }
  textarea {
    flex: 1; min-height: 44px; max-height: 120px; resize: vertical;
    background: var(--card-2); color: var(--text);
    border: 1px solid var(--border); border-radius: 12px;
    padding: 10px 12px; font-size: 14px; font-family: inherit; outline: none;
  }
  textarea:focus { border-color: rgba(59,130,246,0.65); }
  .send-btn {
    border: none; border-radius: 12px; padding: 0 16px;
    background: var(--accent); color: #fff;
    font-size: 14px; font-weight: 600; cursor: pointer; flex-shrink: 0;
  }
  .send-btn:active { background: var(--accent-2); }
  .list { display: flex; flex-direction: column; gap: 9px; }
  .item {
    background: var(--card-2);
    border: 1px solid var(--border);
    border-radius: 13px;
    padding: 11px 12px;
    display: flex; flex-direction: column; gap: 8px;
  }
  .item-row { display: flex; align-items: center; justify-content: space-between; gap: 10px; }
  .item-info { min-width: 0; flex: 1; }
  .item-name {
    font-size: 14px; font-weight: 600; word-break: break-all;
    display: -webkit-box; -webkit-line-clamp: 2; -webkit-box-orient: vertical; overflow: hidden;
  }
  .item-text {
    font-size: 14px; color: #e5eaf3; white-space: pre-wrap; word-break: break-word;
    max-height: 140px; overflow-y: auto;
  }
  .item-meta { font-size: 11.5px; color: var(--muted); margin-top: 2px; display: flex; gap: 8px; align-items: center; }
  .tag {
    font-size: 10.5px; font-weight: 600; padding: 2px 7px; border-radius: 999px;
  }
  .tag-mac { background: rgba(59,130,246,0.18); color: #60a5fa; }
  .tag-phone { background: rgba(34,197,94,0.16); color: #4ade80; }
  .tag-text { background: rgba(168,85,247,0.18); color: #c084fc; }
  .actions { display: flex; gap: 8px; flex-wrap: wrap; }
  .act-btn {
    text-decoration: none; border: none; cursor: pointer;
    padding: 7px 13px; border-radius: 10px; font-size: 13px; font-weight: 600;
    display: inline-flex; align-items: center; gap: 5px;
  }
  .act-primary { background: var(--accent); color: #fff; }
  .act-secondary { background: rgba(255,255,255,0.09); color: var(--text); }
  .thumb {
    width: 48px; height: 48px; border-radius: 9px; object-fit: cover;
    background: rgba(255,255,255,0.05); flex-shrink: 0; border: 1px solid var(--border);
  }
  .empty { text-align: center; padding: 18px 8px; font-size: 13px; color: var(--muted); }
  .toast {
    position: fixed; left: 50%; bottom: 24px; transform: translateX(-50%) translateY(20px);
    background: rgba(24,28,38,0.96); color: #fff;
    border: 1px solid rgba(255,255,255,0.15);
    padding: 9px 16px; border-radius: 999px; font-size: 13px; font-weight: 500;
    opacity: 0; pointer-events: none; transition: all .2s ease; z-index: 99;
    box-shadow: 0 10px 28px rgba(0,0,0,0.45);
  }
  .toast.show { opacity: 1; transform: translateX(-50%) translateY(0); }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <div class="title-box">
      <div id="statusDot" class="dot"></div>
      <h1>灵屿快传</h1>
    </div>
    <div id="deviceBadge" class="dev-badge">已连接 Mac</div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>发给 Mac</span>
      <span style="font-weight:400;font-size:11.5px;">原画质直传 · 支持多选</span>
    </div>

    <label class="upload-btn" for="fileInput">
      <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="#60a5fa" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"></path>
        <polyline points="17 8 12 3 7 8"></polyline>
        <line x1="12" y1="3" x2="12" y2="15"></line>
      </svg>
      <div class="big">选择照片 / 视频 / 任意文件</div>
      <div class="sub">自动保存到 Mac「下载 / 灵屿快传」</div>
    </label>
    <input id="fileInput" type="file" multiple style="display:none">

    <div id="progressBox" class="progress-box">
      <div class="progress-top">
        <span id="progressName" class="progress-name">准备上传…</span>
        <span id="progressPct" class="progress-pct">0%</span>
      </div>
      <div class="bar-bg"><div id="progressFill" class="bar-fill"></div></div>
      <div class="progress-foot">
        <span id="progressDetail">0 MB / 0 MB</span>
        <button id="cancelBtn" class="cancel-btn" type="button">取消</button>
      </div>
    </div>

    <div class="text-row">
      <textarea id="textInput" rows="1" placeholder="输入文字或粘贴链接发给 Mac…"></textarea>
      <button id="sendTextBtn" class="send-btn" type="button">发送</button>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>Mac 发来的内容</span>
      <span id="macCount" style="font-weight:500;">0 条</span>
    </div>
    <div id="macList" class="list">
      <div class="empty">把文件拖到 Mac 灵动岛「快传」里，这里会自动出现下载卡片</div>
    </div>
  </div>

  <div class="card">
    <div class="card-title">
      <span>已发给 Mac</span>
      <span id="phoneCount" style="font-weight:500;">0 条</span>
    </div>
    <div id="phoneList" class="list">
      <div class="empty">还没有发给 Mac 的记录</div>
    </div>
  </div>
</div>

<div id="toast" class="toast"></div>

<script>
let lastRev = -1;
let currentXHR = null;
let uploadCancelled = false;

const $ = (id) => document.getElementById(id);

function showToast(msg) {
  const el = $('toast');
  el.textContent = msg;
  el.classList.add('show');
  clearTimeout(showToast._t);
  showToast._t = setTimeout(() => el.classList.remove('show'), 2200);
}

function fmtSize(bytes) {
  if (!bytes || bytes <= 0) return '0 B';
  const units = ['B', 'KB', 'MB', 'GB'];
  let v = bytes, i = 0;
  while (v >= 1024 && i < units.length - 1) { v /= 1024; i++; }
  return v.toFixed(i === 0 ? 0 : (v >= 100 ? 0 : 1)) + ' ' + units[i];
}

function fmtTime(ts) {
  const d = new Date(ts * 1000);
  const hh = String(d.getHours()).padStart(2, '0');
  const mm = String(d.getMinutes()).padStart(2, '0');
  return hh + ':' + mm;
}

function extractURL(text) {
  if (!text) return null;
  const m = text.match(/https?:\\/\\/[^\\s]+/i);
  return m ? m[0] : null;
}

function copyText(text) {
  if (navigator.clipboard && window.isSecureContext) {
    navigator.clipboard.writeText(text).then(() => showToast('已复制到手机剪贴板')).catch(() => fallbackCopy(text));
  } else {
    fallbackCopy(text);
  }
}

function fallbackCopy(text) {
  const ta = document.createElement('textarea');
  ta.value = text;
  ta.setAttribute('readonly', '');
  ta.style.position = 'fixed';
  ta.style.top = '-9999px';
  ta.style.left = '-9999px';
  document.body.appendChild(ta);
  ta.focus();
  ta.select();
  ta.setSelectionRange(0, text.length);
  let ok = false;
  try { ok = document.execCommand('copy'); } catch (e) {}
  document.body.removeChild(ta);
  showToast(ok ? '已复制到手机剪贴板' : '请长按文字手动复制');
}

function escHTML(str) {
  return String(str).replace(/[&<>"']/g, (c) => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

function renderLists(items) {
  const fromMac = items.filter(x => x.kind === 'sharedFile' || x.kind === 'sentText');
  const toMac = items.filter(x => x.kind === 'receivedFile' || x.kind === 'receivedText');

  $('macCount').textContent = fromMac.length + ' 条';
  $('phoneCount').textContent = toMac.length + ' 条';

  if (fromMac.length === 0) {
    $('macList').innerHTML = '<div class="empty">把文件拖到 Mac 灵动岛「快传」里，这里会自动出现下载卡片</div>';
  } else {
    $('macList').innerHTML = '';
    fromMac.forEach(item => {
      const card = document.createElement('div');
      card.className = 'item';
      if (item.kind === 'sharedFile') {
        const dlUrl = '/api/download/' + encodeURIComponent(item.id);
        const pvUrl = '/api/preview/' + encodeURIComponent(item.id);
        card.innerHTML = `
          <div class="item-row">
            ${item.isImage ? `<a href="${pvUrl}" target="_blank"><img class="thumb" src="${pvUrl}" loading="lazy"></a>` : ''}
            <div class="item-info">
              <div class="item-name">${escHTML(item.title)}</div>
              <div class="item-meta">
                <span class="tag tag-mac">Mac 文件</span>
                <span>${fmtSize(item.fileSize)}</span>
                <span>${fmtTime(item.timestamp)}</span>
              </div>
            </div>
          </div>
          <div class="actions">
            <a class="act-btn act-primary" href="${dlUrl}" download="${escHTML(item.title)}">下载保存</a>
            ${item.isImage ? `<a class="act-btn act-secondary" href="${pvUrl}" target="_blank">原图预览</a>` : ''}
          </div>
        `;
      } else {
        const txt = item.text || item.title || '';
        const link = extractURL(txt);
        card.innerHTML = `
          <div class="item-text">${escHTML(txt)}</div>
          <div class="item-meta">
            <span class="tag tag-text">Mac 文字</span>
            <span>${fmtTime(item.timestamp)}</span>
          </div>
          <div class="actions"></div>
        `;
        const actions = card.querySelector('.actions');
        const cp = document.createElement('button');
        cp.className = 'act-btn act-primary';
        cp.textContent = '复制文字';
        cp.onclick = () => copyText(txt);
        actions.appendChild(cp);
        if (link) {
          const a = document.createElement('a');
          a.className = 'act-btn act-secondary';
          a.href = link;
          a.target = '_blank';
          a.rel = 'noopener';
          a.textContent = '打开链接';
          actions.appendChild(a);
        }
      }
      $('macList').appendChild(card);
    });
  }

  if (toMac.length === 0) {
    $('phoneList').innerHTML = '<div class="empty">还没有发给 Mac 的记录</div>';
  } else {
    $('phoneList').innerHTML = '';
    toMac.forEach(item => {
      const card = document.createElement('div');
      card.className = 'item';
      if (item.kind === 'receivedFile') {
        card.innerHTML = `
          <div class="item-info">
            <div class="item-name">${escHTML(item.title)}</div>
            <div class="item-meta">
              <span class="tag tag-phone">已存入 Mac</span>
              <span>${fmtSize(item.fileSize)}</span>
              <span>${fmtTime(item.timestamp)}</span>
            </div>
          </div>
        `;
      } else {
        card.innerHTML = `
          <div class="item-text">${escHTML(item.text || item.title || '')}</div>
          <div class="item-meta">
            <span class="tag tag-phone">已发文字</span>
            <span>${fmtTime(item.timestamp)}</span>
          </div>
        `;
      }
      $('phoneList').appendChild(card);
    });
  }
}

async function pollState(force) {
  if (document.hidden && !force) return;
  try {
    const url = force ? '/api/state' : ('/api/state?rev=' + lastRev);
    const res = await fetch(url, { cache: 'no-store' });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    const data = await res.json();
    $('statusDot').classList.remove('offline');
    if (data.deviceName) $('deviceBadge').textContent = data.deviceName;
    if (!data.unchanged) {
      lastRev = data.revision;
      renderLists(data.items || []);
    }
  } catch (e) {
    $('statusDot').classList.add('offline');
    $('deviceBadge').textContent = '连接已断开';
  }
}

function uploadSingleFile(file, idx, totalCount) {
  return new Promise((resolve, reject) => {
    const xhr = new XMLHttpRequest();
    currentXHR = xhr;
    const startTs = Date.now();
    $('progressBox').style.display = 'block';
    const prefix = totalCount > 1 ? `(${idx + 1}/${totalCount}) ` : '';
    $('progressName').textContent = prefix + file.name;
    $('progressPct').textContent = '0%';
    $('progressFill').style.width = '0%';
    $('progressDetail').textContent = '0 B / ' + fmtSize(file.size);

    xhr.upload.onprogress = (e) => {
      if (!e.lengthComputable) return;
      const pct = Math.min(100, Math.round((e.loaded / e.total) * 100));
      const elapsed = Math.max(0.1, (Date.now() - startTs) / 1000);
      const speed = fmtSize(e.loaded / elapsed) + '/s';
      $('progressPct').textContent = pct + '%';
      $('progressFill').style.width = pct + '%';
      $('progressDetail').textContent = `${fmtSize(e.loaded)} / ${fmtSize(e.total)} · ${speed}`;
    };

    xhr.onload = () => {
      currentXHR = null;
      if (xhr.status >= 200 && xhr.status < 300) {
        resolve();
      } else {
        reject(new Error('HTTP ' + xhr.status));
      }
    };
    xhr.onerror = () => { currentXHR = null; reject(new Error('网络错误')); };
    xhr.onabort = () => { currentXHR = null; reject(new Error('已取消')); };

    xhr.open('POST', '/api/upload?name=' + encodeURIComponent(file.name), true);
    xhr.setRequestHeader('Content-Type', 'application/octet-stream');
    xhr.send(file);
  });
}

$('fileInput').addEventListener('change', async (e) => {
  const files = Array.from(e.target.files || []);
  e.target.value = '';
  if (!files.length) return;
  uploadCancelled = false;
  let successCount = 0;
  for (let i = 0; i < files.length; i++) {
    if (uploadCancelled) break;
    try {
      await uploadSingleFile(files[i], i, files.length);
      successCount++;
      pollState(true);
    } catch (err) {
      if (uploadCancelled) {
        showToast('已取消上传');
      } else {
        showToast('上传失败：' + err.message);
      }
      break;
    }
  }
  $('progressBox').style.display = 'none';
  if (successCount > 0 && !uploadCancelled) {
    showToast(`已传送 ${successCount} 个文件到 Mac`);
    pollState(true);
  }
});

$('cancelBtn').addEventListener('click', () => {
  uploadCancelled = true;
  if (currentXHR) currentXHR.abort();
});

$('sendTextBtn').addEventListener('click', async () => {
  const txt = $('textInput').value.trim();
  if (!txt) { showToast('请先输入文字或链接'); return; }
  $('sendTextBtn').disabled = true;
  try {
    const res = await fetch('/api/text', {
      method: 'POST',
      headers: { 'Content-Type': 'application/json; charset=utf-8' },
      body: JSON.stringify({ text: txt })
    });
    if (!res.ok) throw new Error('HTTP ' + res.status);
    $('textInput').value = '';
    showToast('已发送文字到 Mac');
    pollState(true);
  } catch (err) {
    showToast('发送失败：' + err.message);
  } finally {
    $('sendTextBtn').disabled = false;
  }
});

document.addEventListener('visibilitychange', () => {
  if (!document.hidden) pollState(true);
});

pollState(true);
setInterval(() => pollState(false), 1200);
</script>
</body>
</html>
"""
}
