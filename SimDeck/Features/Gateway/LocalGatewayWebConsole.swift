import Foundation

/// Self-contained, zero-dependency, responsive Apple-style LAN Web Console for `LocalGatewayServer`.
/// Works 100% offline inside private LAN / Tailscale with strict XSS escaping and Bearer token auth.
enum LocalGatewayWebConsole {
    static let html: String = #"""
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover" />
<title>SimDeck 局域网控制台</title>
<style>
  :root {
    --bg: #0b1120;
    --bg-elev: rgba(17, 25, 44, 0.86);
    --card: #131d33;
    --card-2: #0f172a;
    --border: rgba(148, 163, 184, 0.16);
    --border-strong: rgba(148, 163, 184, 0.28);
    --text: #f1f5f9;
    --text-2: #94a3b8;
    --text-3: #64748b;
    --accent: #3b82f6;
    --accent-soft: rgba(59, 130, 246, 0.16);
    --green: #22c55e;
    --green-soft: rgba(34, 197, 94, 0.15);
    --orange: #f59e0b;
    --orange-soft: rgba(245, 158, 11, 0.16);
    --red: #ef4444;
    --red-soft: rgba(239, 68, 68, 0.16);
    --bubble-in: #1e293b;
    --bubble-out: #2563eb;
    --shadow: 0 12px 32px rgba(2, 6, 23, 0.42);
    --radius: 16px;
  }
  [data-theme="light"] {
    --bg: #f1f5f9;
    --bg-elev: rgba(255, 255, 255, 0.86);
    --card: #ffffff;
    --card-2: #f8fafc;
    --border: rgba(15, 23, 42, 0.09);
    --border-strong: rgba(15, 23, 42, 0.16);
    --text: #0f172a;
    --text-2: #475569;
    --text-3: #94a3b8;
    --accent: #2563eb;
    --accent-soft: rgba(37, 99, 235, 0.10);
    --green: #16a34a;
    --green-soft: rgba(22, 163, 74, 0.12);
    --orange: #d97706;
    --orange-soft: rgba(217, 119, 6, 0.12);
    --red: #dc2626;
    --red-soft: rgba(220, 38, 38, 0.12);
    --bubble-in: #e2e8f0;
    --bubble-out: #2563eb;
    --shadow: 0 8px 24px rgba(15, 23, 42, 0.08);
  }
  * { box-sizing: border-box; }
  html, body { margin: 0; padding: 0; min-height: 100%; background: var(--bg); color: var(--text); font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Helvetica Neue", sans-serif; -webkit-font-smoothing: antialiased; }
  button, input, textarea, select { font: inherit; color: inherit; }
  button { cursor: pointer; border: none; transition: transform .12s ease, opacity .15s ease, background .15s ease; }
  button:active:not(:disabled) { transform: scale(0.97); }
  button:disabled { opacity: 0.45; cursor: not-allowed; }
  .mono { font-family: ui-monospace, SFMono-Regular, Menlo, Monaco, Consolas, monospace; }

  /* Top sticky nav */
  .topbar {
    position: sticky; top: 0; z-index: 40;
    backdrop-filter: saturate(180%) blur(18px);
    -webkit-backdrop-filter: saturate(180%) blur(18px);
    background: var(--bg-elev);
    border-bottom: 1px solid var(--border);
  }
  .topbar-inner {
    max-width: 1200px; margin: 0 auto; padding: 12px 18px;
    display: flex; align-items: center; justify-content: space-between; gap: 12px; flex-wrap: wrap;
  }
  .brand { display: flex; align-items: center; gap: 10px; }
  .brand-logo {
    width: 34px; height: 34px; border-radius: 10px;
    background: linear-gradient(135deg, #3b82f6, #06b6d4);
    display: grid; place-items: center; color: #fff; font-weight: 800; font-size: 16px;
    box-shadow: 0 4px 14px rgba(59,130,246,0.35);
  }
  .brand-title { font-size: 16px; font-weight: 700; letter-spacing: -0.01em; }
  .brand-sub { font-size: 11px; color: var(--text-2); display: flex; align-items: center; gap: 6px; margin-top: 1px; }
  .top-actions { display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }

  .pill {
    display: inline-flex; align-items: center; gap: 5px;
    padding: 4px 10px; border-radius: 999px; font-size: 11.5px; font-weight: 600;
    border: 1px solid var(--border); background: var(--card);
  }
  .pill.green { color: var(--green); background: var(--green-soft); border-color: transparent; }
  .pill.orange { color: var(--orange); background: var(--orange-soft); border-color: transparent; }
  .pill.red { color: var(--red); background: var(--red-soft); border-color: transparent; }
  .pill.blue { color: var(--accent); background: var(--accent-soft); border-color: transparent; }
  .dot { width: 7px; height: 7px; border-radius: 50%; background: currentColor; display: inline-block; }

  .btn {
    display: inline-flex; align-items: center; justify-content: center; gap: 6px;
    padding: 7px 13px; border-radius: 10px; font-size: 13px; font-weight: 600;
    background: var(--card); border: 1px solid var(--border-strong); color: var(--text);
  }
  .btn:hover:not(:disabled) { border-color: var(--accent); }
  .btn.primary { background: var(--accent); border-color: transparent; color: #fff; }
  .btn.primary:hover:not(:disabled) { opacity: 0.92; }
  .btn.green { background: var(--green); border-color: transparent; color: #fff; }
  .btn.danger { background: var(--red-soft); border-color: transparent; color: var(--red); }
  .btn.sm { padding: 5px 10px; font-size: 12px; border-radius: 8px; }
  .btn.icon { padding: 7px 9px; }

  select.ctrl {
    padding: 6px 10px; border-radius: 10px; font-size: 12px; font-weight: 600;
    background: var(--card); border: 1px solid var(--border-strong); color: var(--text);
  }

  /* Auth screen */
  .auth-wrap {
    max-width: 440px; margin: 72px auto 40px; padding: 0 18px;
  }
  .auth-card {
    background: var(--card); border: 1px solid var(--border); border-radius: 22px;
    padding: 28px 24px; box-shadow: var(--shadow);
  }
  .auth-head { text-align: center; margin-bottom: 22px; }
  .auth-head .brand-logo { width: 52px; height: 52px; font-size: 24px; border-radius: 15px; margin: 0 auto 12px; }
  .auth-head h1 { font-size: 20px; margin: 0 0 6px; }
  .auth-head p { font-size: 13px; color: var(--text-2); margin: 0; line-height: 1.5; }
  .input-group { display: flex; gap: 8px; margin-bottom: 12px; }
  .input {
    width: 100%; padding: 10px 13px; border-radius: 11px;
    background: var(--card-2); border: 1px solid var(--border-strong);
    color: var(--text); font-size: 14px; outline: none;
  }
  .input:focus { border-color: var(--accent); box-shadow: 0 0 0 3px var(--accent-soft); }
  .err-text { color: var(--red); font-size: 12.5px; margin-top: 8px; min-height: 18px; }

  /* Main layout */
  .main { max-width: 1200px; margin: 0 auto; padding: 18px 18px 48px; }
  .kpi-grid {
    display: grid; grid-template-columns: repeat(4, minmax(0, 1fr)); gap: 12px; margin-bottom: 18px;
  }
  @media (max-width: 960px) { .kpi-grid { grid-template-columns: repeat(2, minmax(0, 1fr)); } }
  @media (max-width: 540px) { .kpi-grid { grid-template-columns: 1fr; } }
  .kpi {
    background: var(--card); border: 1px solid var(--border); border-radius: var(--radius);
    padding: 14px 16px; box-shadow: var(--shadow); display: flex; flex-direction: column; gap: 6px;
  }
  .kpi-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
  .kpi-label { font-size: 12px; color: var(--text-2); font-weight: 600; }
  .kpi-val { font-size: 16px; font-weight: 700; white-space: nowrap; overflow: hidden; text-overflow: ellipsis; }
  .kpi-sub { font-size: 12px; color: var(--text-2); display: flex; align-items: center; justify-content: space-between; gap: 6px; flex-wrap: wrap; }
  .kpi-actions { display: flex; gap: 6px; margin-top: 4px; flex-wrap: wrap; }

  .bat-bar { height: 5px; border-radius: 99px; background: var(--border-strong); overflow: hidden; flex: 1; min-width: 60px; }
  .bat-fill { height: 100%; border-radius: 99px; background: var(--green); transition: width .3s ease; }

  /* Tabs */
  .tabs {
    display: flex; gap: 6px; padding: 5px; border-radius: 14px;
    background: var(--card); border: 1px solid var(--border);
    margin-bottom: 16px; overflow-x: auto;
  }
  .tab {
    flex: 1; min-width: 110px; padding: 9px 14px; border-radius: 10px;
    background: transparent; color: var(--text-2); font-size: 13.5px; font-weight: 600;
    display: inline-flex; align-items: center; justify-content: center; gap: 7px;
  }
  .tab:hover { color: var(--text); }
  .tab.active { background: var(--accent); color: #fff; box-shadow: 0 4px 12px rgba(59,130,246,0.28); }
  .badge {
    background: var(--red); color: #fff; font-size: 10.5px; font-weight: 700;
    padding: 1px 6px; border-radius: 99px; min-width: 18px; text-align: center;
  }
  .tab.active .badge { background: rgba(255,255,255,0.28); }

  .panel { display: none; }
  .panel.active { display: block; }

  /* SMS split layout */
  .sms-shell {
    display: grid; grid-template-columns: 340px minmax(0, 1fr); gap: 14px;
    min-height: 540px; max-height: 72vh;
  }
  @media (max-width: 820px) {
    .sms-shell { grid-template-columns: 1fr; max-height: none; }
    .sms-shell.in-thread .sms-list-pane { display: none; }
    .sms-shell:not(.in-thread) .sms-chat-pane { display: none; }
  }
  .pane {
    background: var(--card); border: 1px solid var(--border); border-radius: var(--radius);
    display: flex; flex-direction: column; overflow: hidden; box-shadow: var(--shadow);
  }
  .pane-head {
    padding: 12px 14px; border-bottom: 1px solid var(--border);
    display: flex; align-items: center; justify-content: space-between; gap: 8px; flex-wrap: wrap;
  }
  .pane-title { font-size: 14px; font-weight: 700; }
  .conv-list { flex: 1; overflow-y: auto; padding: 8px; display: flex; flex-direction: column; gap: 4px; }
  .conv-item {
    width: 100%; text-align: left; padding: 10px 12px; border-radius: 12px;
    background: transparent; border: 1px solid transparent; display: flex; flex-direction: column; gap: 4px;
  }
  .conv-item:hover { background: var(--card-2); }
  .conv-item.active { background: var(--accent-soft); border-color: rgba(59,130,246,0.35); }
  .conv-top { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
  .conv-peer { font-size: 13.5px; font-weight: 700; display: flex; align-items: center; gap: 6px; overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .conv-time { font-size: 11px; color: var(--text-3); flex-shrink: 0; }
  .conv-preview { font-size: 12.5px; color: var(--text-2); overflow: hidden; text-overflow: ellipsis; white-space: nowrap; }
  .conv-meta { font-size: 11px; color: var(--text-3); }
  .unread-dot { width: 8px; height: 8px; border-radius: 50%; background: var(--accent); flex-shrink: 0; }

  .chat-scroll {
    flex: 1; overflow-y: auto; padding: 16px; display: flex; flex-direction: column; gap: 10px;
    background: var(--card-2);
  }
  .msg-row { display: flex; flex-direction: column; max-width: 82%; }
  .msg-row.in { align-self: flex-start; align-items: flex-start; }
  .msg-row.out { align-self: flex-end; align-items: flex-end; }
  .bubble {
    padding: 10px 13px; border-radius: 15px; font-size: 13.5px; line-height: 1.5;
    white-space: pre-wrap; word-break: break-word; position: relative;
  }
  .msg-row.in .bubble { background: var(--bubble-in); color: var(--text); border-bottom-left-radius: 5px; }
  .msg-row.out .bubble { background: var(--bubble-out); color: #fff; border-bottom-right-radius: 5px; }
  .msg-foot {
    display: flex; align-items: center; gap: 8px; margin-top: 3px; font-size: 11px; color: var(--text-3);
  }
  .copy-link {
    background: transparent; color: var(--accent); font-size: 11px; font-weight: 600; padding: 1px 4px; border-radius: 4px;
  }
  .copy-link:hover { background: var(--accent-soft); }
  .chat-compose {
    padding: 10px 12px; border-top: 1px solid var(--border); background: var(--card);
    display: flex; flex-direction: column; gap: 8px;
  }
  .compose-row { display: flex; gap: 8px; align-items: flex-end; }
  .compose-row textarea { resize: none; min-height: 40px; max-height: 110px; }
  .mobile-back { display: none; }
  @media (max-width: 820px) { .mobile-back { display: inline-flex; } }

  /* Profiles grid */
  .slot-strip {
    display: flex; gap: 8px; flex-wrap: wrap; margin-bottom: 14px;
  }
  .profile-grid {
    display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 12px;
  }
  @media (max-width: 720px) { .profile-grid { grid-template-columns: 1fr; } }
  .pcard {
    background: var(--card); border: 1px solid var(--border); border-radius: var(--radius);
    padding: 16px; box-shadow: var(--shadow); display: flex; flex-direction: column; gap: 10px;
  }
  .pcard.active-card { border-color: rgba(34,197,94,0.55); box-shadow: 0 0 0 1px rgba(34,197,94,0.25), var(--shadow); }
  .pcard-top { display: flex; align-items: flex-start; gap: 12px; }
  .pflag {
    width: 44px; height: 44px; border-radius: 12px; background: var(--card-2);
    border: 1px solid var(--border); display: grid; place-items: center; font-size: 24px; flex-shrink: 0;
  }
  .pinfo { flex: 1; min-width: 0; }
  .ptitle { font-size: 15px; font-weight: 700; display: flex; align-items: center; gap: 8px; flex-wrap: wrap; }
  .psub { font-size: 12.5px; color: var(--text-2); margin-top: 2px; }
  .piccid {
    font-size: 11.5px; color: var(--text-3); margin-top: 4px; cursor: pointer;
    display: inline-flex; align-items: center; gap: 4px;
  }
  .piccid:hover { color: var(--accent); }
  .pcard-foot { display: flex; gap: 8px; flex-wrap: wrap; padding-top: 4px; border-top: 1px solid var(--border); }

  /* Calls & Logs */
  .list-card {
    background: var(--card); border: 1px solid var(--border); border-radius: var(--radius);
    overflow: hidden; box-shadow: var(--shadow);
  }
  .call-row {
    display: flex; align-items: center; justify-content: space-between; gap: 12px;
    padding: 12px 16px; border-bottom: 1px solid var(--border);
  }
  .call-row:last-child { border-bottom: none; }
  .call-left { display: flex; align-items: center; gap: 12px; min-width: 0; }
  .call-ico {
    width: 34px; height: 34px; border-radius: 10px; display: grid; place-items: center; font-size: 15px; flex-shrink: 0;
    background: var(--card-2); border: 1px solid var(--border);
  }
  .call-ico.missed { background: var(--red-soft); color: var(--red); border-color: transparent; }
  .log-box {
    background: #070b14; color: #cbd5e1; padding: 14px 16px; font-size: 12px; line-height: 1.6;
    max-height: 62vh; overflow-y: auto; white-space: pre-wrap; word-break: break-word;
  }
  .empty { padding: 48px 20px; text-align: center; color: var(--text-2); font-size: 13.5px; }

  /* Modal */
  .modal-bg {
    position: fixed; inset: 0; z-index: 60; background: rgba(2, 6, 23, 0.65);
    backdrop-filter: blur(6px); display: none; place-items: center; padding: 18px;
  }
  .modal-bg.open { display: grid; }
  .modal {
    width: 100%; max-width: 460px; background: var(--card); border: 1px solid var(--border-strong);
    border-radius: 20px; padding: 20px; box-shadow: var(--shadow);
  }
  .modal h3 { margin: 0 0 14px; font-size: 16px; }
  .field { margin-bottom: 12px; }
  .field label { display: block; font-size: 12px; color: var(--text-2); margin-bottom: 5px; font-weight: 600; }
  .modal-foot { display: flex; justify-content: flex-end; gap: 8px; margin-top: 14px; }

  /* Toast */
  .toast {
    position: fixed; bottom: 24px; left: 50%; transform: translateX(-50%) translateY(16px);
    z-index: 80; background: rgba(15, 23, 42, 0.94); color: #fff; padding: 9px 16px;
    border-radius: 999px; font-size: 13px; font-weight: 600; opacity: 0; pointer-events: none;
    transition: opacity .2s ease, transform .2s ease; box-shadow: 0 8px 24px rgba(0,0,0,0.35);
    border: 1px solid rgba(255,255,255,0.12);
  }
  .toast.show { opacity: 1; transform: translateX(-50%) translateY(0); }
</style>
</head>
<body>
  <header class="topbar">
    <div class="topbar-inner">
      <div class="brand">
        <div class="brand-logo">S</div>
        <div>
          <div class="brand-title">SimDeck 局域网控制台</div>
          <div class="brand-sub" id="topSub">等待 Bearer Token 认证</div>
        </div>
      </div>
      <div class="top-actions" id="topActions">
        <span class="pill" id="tlsPill" style="display:none"></span>
        <span class="pill" id="modePill" style="display:none"></span>
        <select id="autoRefresh" class="ctrl" title="自动刷新间隔" style="display:none">
          <option value="5000">自动 5s</option>
          <option value="15000" selected>自动 15s</option>
          <option value="0">手动刷新</option>
        </select>
        <button class="btn sm" id="btnRefresh" style="display:none">↻ 刷新</button>
        <button class="btn icon sm" id="btnTheme" title="切换明暗主题">🌓</button>
        <button class="btn danger sm" id="btnLogout" style="display:none">退出</button>
      </div>
    </div>
  </header>

  <!-- Auth View -->
  <section class="auth-wrap" id="authView">
    <div class="auth-card">
      <div class="auth-head">
        <div class="brand-logo">S</div>
        <h1>连接 SimDeck 局域网网关</h1>
        <p>请在 iPad / iPhone 端「网关」页复制 Bearer Token 并粘贴到下方。Token 仅缓存在当前浏览器标签页会话中。</p>
      </div>
      <div class="input-group">
        <input id="tok" class="input mono" type="password" placeholder="粘贴 Bearer Token…" autocomplete="off" />
        <button class="btn icon" id="btnToggleTok" type="button" title="显示/隐藏 Token">👁</button>
      </div>
      <button class="btn primary" id="btnConnect" style="width:100%;padding:11px">安全连接控制台</button>
      <div class="err-text" id="authErr"></div>
    </div>
  </section>

  <!-- Main Dashboard -->
  <main class="main" id="appView" style="display:none">
    <div class="kpi-grid">
      <div class="kpi">
        <div class="kpi-top">
          <span class="kpi-label">USB 读卡器</span>
          <span class="pill" id="kpiReaderBadge">—</span>
        </div>
        <div class="kpi-val" id="kpiReaderVal">—</div>
        <div class="kpi-sub">
          <span id="kpiReaderSub">—</span>
          <span class="mono" id="kpiPLMN"></span>
        </div>
      </div>

      <div class="kpi">
        <div class="kpi-top">
          <span class="kpi-label">当前启用 eSIM</span>
          <span class="pill blue" id="kpiCardCount">0 张</span>
        </div>
        <div class="kpi-val" id="kpiCardVal">—</div>
        <div class="kpi-sub">
          <span class="mono" id="kpiCardICCID">—</span>
        </div>
      </div>

      <div class="kpi">
        <div class="kpi-top">
          <span class="kpi-label">Wi-Fi 通话 (VoWiFi)</span>
          <span class="pill" id="kpiVoBadge">—</span>
        </div>
        <div class="kpi-val" id="kpiVoVal">—</div>
        <div class="kpi-sub"><span class="mono" id="kpiVoSub">—</span></div>
        <div class="kpi-actions" id="kpiVoActions"></div>
      </div>

      <div class="kpi">
        <div class="kpi-top">
          <span class="kpi-label">设备状态 & 巡检</span>
          <span class="pill" id="kpiPatrolBadge">空闲</span>
        </div>
        <div class="kpi-val" id="kpiBatVal">—</div>
        <div class="kpi-sub">
          <div class="bat-bar"><div class="bat-fill" id="kpiBatFill" style="width:0%"></div></div>
          <span id="kpiAutoStop"></span>
        </div>
        <div class="kpi-actions" id="kpiPatrolActions"></div>
      </div>
    </div>

    <nav class="tabs" id="tabBar">
      <button class="tab active" data-tab="sms">💬 短信中心 <span class="badge" id="tabUnread" style="display:none">0</span></button>
      <button class="tab" data-tab="profiles">💳 eSIM 卡槽</button>
      <button class="tab" data-tab="calls">📞 通话记录</button>
      <button class="tab" data-tab="logs">🪵 运行日志</button>
    </nav>

    <!-- SMS Panel -->
    <section class="panel active" id="panel-sms">
      <div class="sms-shell" id="smsShell">
        <div class="pane sms-list-pane">
          <div class="pane-head">
            <input id="smsSearch" class="input" placeholder="搜索号码、联系人或短信内容…" style="flex:1;padding:7px 10px;font-size:13px" />
            <button class="btn primary sm" id="btnNewSMS" title="新建短信">＋ 发信</button>
            <button class="btn sm" id="btnMarkRead" title="全部标为已读">已读</button>
          </div>
          <div class="conv-list" id="convList"><div class="empty">加载中…</div></div>
        </div>
        <div class="pane sms-chat-pane">
          <div class="pane-head">
            <div style="display:flex;align-items:center;gap:8px;min-width:0">
              <button class="btn sm mobile-back" id="btnChatBack">← 返回</button>
              <div style="min-width:0">
                <div class="pane-title" id="chatTitle">选择一个会话</div>
                <div class="conv-meta" id="chatSub">点击左侧任意对话查看全部记录</div>
              </div>
            </div>
            <button class="btn sm" id="btnCopyPeer" style="display:none">复制号码</button>
          </div>
          <div class="chat-scroll" id="chatScroll"><div class="empty">暂无选中会话</div></div>
          <div class="chat-compose" id="chatCompose">
            <div class="compose-row">
              <textarea id="replyInput" class="input" rows="1" placeholder="输入回复内容（Ctrl/Cmd + Enter 发送）…"></textarea>
              <button class="btn primary" id="btnSendReply">发送</button>
            </div>
            <div class="conv-meta" id="replyHint"></div>
          </div>
        </div>
      </div>
    </section>

    <!-- Profiles Panel -->
    <section class="panel" id="panel-profiles">
      <div class="slot-strip" id="slotStrip"></div>
      <div class="profile-grid" id="profileGrid"><div class="empty">加载中…</div></div>
    </section>

    <!-- Calls Panel -->
    <section class="panel" id="panel-calls">
      <div class="list-card" id="callList"><div class="empty">暂无通话记录</div></div>
    </section>

    <!-- Logs Panel -->
    <section class="panel" id="panel-logs">
      <div class="pane">
        <div class="pane-head">
          <div style="display:flex;gap:6px">
            <button class="btn sm primary" data-logsrc="vowifi" id="btnLogVoWiFi">VoWiFi 信令日志</button>
            <button class="btn sm" data-logsrc="reader" id="btnLogReader">读卡器 APDU 日志</button>
          </div>
          <div style="display:flex;gap:8px;align-items:center">
            <input id="logFilter" class="input" placeholder="过滤关键字…" style="width:180px;padding:5px 10px;font-size:12.5px" />
            <button class="btn sm" id="btnCopyLogs">复制日志</button>
          </div>
        </div>
        <div class="log-box mono" id="logBox">加载中…</div>
      </div>
    </section>
  </main>

  <!-- Compose New SMS Modal -->
  <div class="modal-bg" id="composeModal">
    <div class="modal">
      <h3>新建短信</h3>
      <div class="field">
        <label>收件人号码</label>
        <input id="newTo" class="input mono" placeholder="例如 +447884490307 或 +639..." />
      </div>
      <div class="field">
        <label>短信正文</label>
        <textarea id="newBody" class="input" rows="4" placeholder="输入短信内容（自动支持长短信分片）…"></textarea>
        <div class="conv-meta" id="newBodyCount" style="margin-top:4px">0 字</div>
      </div>
      <div class="modal-foot">
        <button class="btn" id="btnCloseModal">取消</button>
        <button class="btn primary" id="btnConfirmNewSMS">立即发送</button>
      </div>
    </div>
  </div>

  <div class="toast" id="toast"></div>

<script>
(() => {
  const $ = id => document.getElementById(id);
  const esc = s => String(s ?? '').replace(/&/g,'&amp;').replace(/</g,'&lt;').replace(/>/g,'&gt;').replace(/"/g,'&quot;').replace(/'/g,'&#39;');

  const state = {
    token: sessionStorage.getItem('sd_tok') || '',
    status: null,
    profiles: [],
    slots: [],
    messages: [],
    calls: [],
    logs: { vowifi: [], reader: [] },
    activeTab: 'sms',
    selectedConvKey: null,
    logSrc: 'vowifi',
    timer: null,
    busy: false
  };

  // Theme init
  const savedTheme = localStorage.getItem('sd_theme');
  if (savedTheme) document.documentElement.dataset.theme = savedTheme;
  else if (window.matchMedia && window.matchMedia('(prefers-color-scheme: light)').matches) {
    document.documentElement.dataset.theme = 'light';
  }
  $('btnTheme').addEventListener('click', () => {
    const next = document.documentElement.dataset.theme === 'light' ? 'dark' : 'light';
    document.documentElement.dataset.theme = next;
    localStorage.setItem('sd_theme', next);
  });

  // Toast
  let toastTimer = null;
  function showToast(msg) {
    const el = $('toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 2200);
  }

  async function copyText(txt, label) {
    try {
      await navigator.clipboard.writeText(txt);
      showToast(label || '已复制到剪贴板');
    } catch {
      const ta = document.createElement('textarea');
      ta.value = txt; document.body.appendChild(ta); ta.select();
      document.execCommand('copy'); ta.remove();
      showToast(label || '已复制到剪贴板');
    }
  }

  function fmtTime(iso) {
    if (!iso) return '';
    const d = new Date(iso);
    if (isNaN(d)) return iso;
    const now = new Date();
    const sameDay = d.toDateString() === now.toDateString();
    const hh = String(d.getHours()).padStart(2,'0');
    const mm = String(d.getMinutes()).padStart(2,'0');
    if (sameDay) return `${hh}:${mm}`;
    return `${d.getMonth()+1}/${d.getDate()} ${hh}:${mm}`;
  }

  function smsSegmentHint(text) {
    const n = text.length;
    if (!n) return '0 字';
    const isAscii = /^[\x00-\x7F]*$/.test(text);
    const segs = isAscii ? (n <= 160 ? 1 : Math.ceil(n / 153)) : (n <= 70 ? 1 : Math.ceil(n / 67));
    return `${n} 字 · ${isAscii ? 'GSM-7' : 'UCS-2'} · ${segs} 段`;
  }

  async function api(path, opt = {}, retries = 1) {
    let lastErr = null;
    for (let attempt = 0; attempt <= retries; attempt++) {
      try {
        const r = await fetch(path, {
          ...opt,
          cache: 'no-store',
          headers: {
            'Authorization': 'Bearer ' + state.token,
            'Content-Type': 'application/json',
            ...(opt.headers || {})
          }
        });
        const j = await r.json().catch(() => ({}));
        if (!r.ok) {
          const err = new Error(
            r.status === 401 ? 'Token 无效或已重置，请重新粘贴'
              : r.status === 429 ? `认证失败次数过多，请 ${j.retry_after_seconds || 600}s 后重试`
              : r.status === 403 ? '当前为只读模式，请在 iPad「网关」开启允许写操作'
              : (j.error || ('HTTP ' + r.status))
          );
          err.status = r.status;
          throw err;
        }
        return j;
      } catch (e) {
        lastErr = e;
        // Only retry transient network/TLS hiccups on idempotent GET calls
        const isGet = !opt.method || opt.method.toUpperCase() === 'GET';
        if (isGet && !e.status && attempt < retries) {
          await new Promise(res => setTimeout(res, 600));
          continue;
        }
        throw e;
      }
    }
    throw lastErr;
  }

  function showApp(loggedIn) {
    $('authView').style.display = loggedIn ? 'none' : 'block';
    $('appView').style.display = loggedIn ? 'block' : 'none';
    ['tlsPill','modePill','autoRefresh','btnRefresh','btnLogout'].forEach(id => {
      $(id).style.display = loggedIn ? '' : 'none';
    });
    if (!loggedIn) {
      clearInterval(state.timer);
      state.timer = null;
      $('topSub').textContent = '等待 Bearer Token 认证';
    }
  }

  function resetAutoRefresh() {
    clearInterval(state.timer);
    state.timer = null;
    const ms = Number($('autoRefresh').value);
    if (ms > 0 && state.token) {
      state.timer = setInterval(() => refreshAll(true), ms);
    }
  }

  async function refreshAll(silent = false) {
    if (!state.token) return;
    try {
      const snap = await api('/api/snapshot', {}, 1);
      state.status = snap.status || null;
      state.profiles = snap.profiles || [];
      state.slots = snap.slots || [];
      state.messages = snap.messages || [];
      state.calls = snap.calls || [];
      state.logs = {
        vowifi: (snap.logs && snap.logs.vowifi) || [],
        reader: (snap.logs && snap.logs.reader) || []
      };
      renderAll();
      if (!silent) showToast('状态已刷新');
    } catch (e) {
      if (e.status === 401) {
        sessionStorage.removeItem('sd_tok');
        state.token = '';
        showApp(false);
        $('authErr').textContent = e.message;
        return;
      }
      if (!silent) showToast('⚠️ 网络波动：' + e.message);
      else $('topSub').textContent = `${location.host} · 连接波动，稍后自动重试…`;
    }
  }

  function renderAll() {
    const s = state.status;
    if (!s) return;

    // Top bar
    const ver = s.app_version ? `v${s.app_version}` : '';
    $('topSub').textContent = `${location.host} ${ver ? '· ' + ver : ''} · 更新于 ${new Date().toLocaleTimeString('zh-CN', {hour12:false})}`;
    const tlsEl = $('tlsPill');
    tlsEl.className = 'pill ' + (location.protocol === 'https:' ? 'green' : 'orange');
    tlsEl.innerHTML = `<span class="dot"></span>${esc(s.tls_mode || (location.protocol === 'https:' ? 'HTTPS' : 'HTTP'))}`;
    const modeEl = $('modePill');
    modeEl.className = 'pill ' + (s.allow_write ? 'blue' : 'orange');
    modeEl.textContent = s.allow_write ? '读写模式' : '仅只读模式';

    // KPI 1: Reader
    const rBadge = $('kpiReaderBadge');
    rBadge.className = 'pill ' + (s.reader_connected ? 'green' : 'red');
    rBadge.innerHTML = `<span class="dot"></span>${s.reader_connected ? '已连接' : '未连接'}`;
    $('kpiReaderVal').textContent = s.reader_connected ? (s.slot_display_name || s.slot_name || 'USB 读卡器') : '未检测到读卡器';
    $('kpiReaderSub').textContent = s.slots_count > 1 ? `共 ${s.slots_count} 个卡槽` : (s.reader_connected ? 'USB CCID 智能卡' : '请检查拓展坞');
    $('kpiPLMN').textContent = s.plmn ? `PLMN ${s.plmn}` : '';

    // KPI 2: Active Card
    $('kpiCardCount').textContent = `${state.profiles.length} 张`;
    $('kpiCardVal').textContent = s.active_profile || '无启用 Profile';
    $('kpiCardICCID').textContent = s.active_iccid || '—';

    // KPI 3: VoWiFi
    const vBadge = $('kpiVoBadge');
    if (s.vowifi_online) {
      vBadge.className = 'pill green';
      vBadge.innerHTML = '<span class="dot"></span>在线';
      $('kpiVoVal').textContent = s.phone_number || 'IMS 已注册';
      $('kpiVoSub').textContent = [s.tunnel_ip, s.tunnel_suite].filter(Boolean).join(' · ') || 'ESP 隧道已通';
    } else if (s.vowifi_running || s.vowifi_reconnecting) {
      vBadge.className = 'pill orange';
      vBadge.innerHTML = `<span class="dot"></span>${s.vowifi_reconnecting ? '重连中' : '握手中'}`;
      $('kpiVoVal').textContent = s.vowifi_status || '正在连接…';
      $('kpiVoSub').textContent = '请稍候…';
    } else {
      vBadge.className = 'pill';
      vBadge.innerHTML = '<span class="dot"></span>离线';
      $('kpiVoVal').textContent = '未连接';
      $('kpiVoSub').textContent = s.vowifi_status || '未启动';
    }
    const voAct = $('kpiVoActions');
    if (s.allow_write) {
      voAct.innerHTML = (s.vowifi_online || s.vowifi_running || s.vowifi_reconnecting)
        ? `<button class="btn danger sm" data-act="vowifi_stop">断开 VoWiFi</button>`
        : `<button class="btn green sm" data-act="vowifi_start" ${s.reader_connected ? '' : 'disabled'}>拉起 VoWiFi</button>`;
    } else {
      voAct.innerHTML = `<span class="conv-meta">只读模式（开启写权限后可操控）</span>`;
    }

    // KPI 4: Battery & Patrol
    const bat = s.battery_percent;
    $('kpiBatVal').textContent = bat >= 0 ? `电量 ${bat}% · 短信 ${s.total_sms || state.messages.length} 条` : `短信 ${s.total_sms || state.messages.length} 条`;
    const fill = $('kpiBatFill');
    fill.style.width = `${Math.max(0, Math.min(100, bat >= 0 ? bat : 0))}%`;
    fill.style.background = bat <= 20 ? 'var(--red)' : (bat <= 45 ? 'var(--orange)' : 'var(--green)');
    if (s.auto_stop_in_seconds > 0) {
      const m = Math.ceil(s.auto_stop_in_seconds / 60);
      $('kpiAutoStop').textContent = `${m}m 后自动停服`;
    } else {
      $('kpiAutoStop').textContent = '常驻运行';
    }
    const pBadge = $('kpiPatrolBadge');
    pBadge.className = 'pill ' + (s.patrolling ? 'green' : '');
    pBadge.textContent = s.patrolling ? `巡检中 ${s.patrol_progress || ''}` : '巡检空闲';
    $('kpiPatrolActions').innerHTML = s.allow_write
      ? (s.patrolling
          ? `<button class="btn danger sm" data-act="patrol_stop">停止巡检</button>`
          : `<button class="btn sm" data-act="patrol_start">立即多卡巡检</button>`)
      : '';

    // Unread badge
    const unread = s.unread_sms || 0;
    const uEl = $('tabUnread');
    uEl.style.display = unread > 0 ? 'inline-block' : 'none';
    uEl.textContent = String(unread);

    renderSMS();
    renderProfiles();
    renderCalls();
    renderLogs();
  }

  function buildConversations() {
    const q = $('smsSearch').value.trim().toLowerCase();
    const map = new Map();
    // state.messages is newest first
    for (const m of state.messages) {
      const lineKey = m.recipient || m.plmn || '';
      const key = `${m.peer}|${lineKey}`;
      if (!map.has(key)) {
        map.set(key, {
          key,
          peer: m.peer,
          contact: m.contact_name || '',
          lineDisplay: m.recipient_display || lineKey,
          latest: m,
          unread: 0,
          items: []
        });
      }
      const c = map.get(key);
      c.items.push(m);
      if (m.unread) c.unread += 1;
    }
    let list = Array.from(map.values());
    if (q) {
      list = list.filter(c =>
        c.peer.toLowerCase().includes(q) ||
        c.contact.toLowerCase().includes(q) ||
        c.lineDisplay.toLowerCase().includes(q) ||
        c.items.some(m => (m.body || '').toLowerCase().includes(q))
      );
    }
    return list;
  }

  function renderSMS() {
    const convs = buildConversations();
    const canWrite = !!(state.status && state.status.allow_write);
    const voOnline = !!(state.status && state.status.vowifi_online);
    $('btnNewSMS').disabled = !canWrite || !voOnline;
    $('btnMarkRead').disabled = !canWrite;

    if (!convs.length) {
      $('convList').innerHTML = `<div class="empty">${state.messages.length ? '没有匹配的短信' : '暂无短信记录'}</div>`;
      $('chatTitle').textContent = '暂无会话';
      $('chatSub').textContent = '收到或发送短信后将自动显示在这里';
      $('btnCopyPeer').style.display = 'none';
      $('chatScroll').innerHTML = '<div class="empty">暂无消息</div>';
      $('btnSendReply').disabled = true;
      $('replyInput').disabled = true;
      $('replyHint').textContent = !canWrite ? '只读模式：在 iPad「网关」开启允许写操作后可直接回复' : (!voOnline ? 'VoWiFi 未连接，无法发短信' : '');
      return;
    }

    if (!state.selectedConvKey || !convs.some(c => c.key === state.selectedConvKey)) {
      state.selectedConvKey = convs[0].key;
    }

    $('convList').innerHTML = convs.map(c => {
      const active = c.key === state.selectedConvKey ? 'active' : '';
      const name = c.contact ? `${c.contact} · ${c.peer}` : c.peer;
      return `<button class="conv-item ${active}" data-conv="${esc(c.key)}">
        <div class="conv-top">
          <div class="conv-peer">${c.unread ? '<span class="unread-dot"></span>' : ''}${esc(name)}</div>
          <div class="conv-time">${esc(fmtTime(c.latest.timestamp))}</div>
        </div>
        <div class="conv-preview">${esc(c.latest.body)}</div>
        <div class="conv-meta">${esc(c.lineDisplay || '默认线路')} · ${c.items.length} 条</div>
      </button>`;
    }).join('');

    const cur = convs.find(c => c.key === state.selectedConvKey);
    if (!cur) return;
    $('chatTitle').textContent = cur.contact ? `${cur.contact} (${cur.peer})` : cur.peer;
    $('chatSub').textContent = `${cur.lineDisplay || '默认线路'} · 共 ${cur.items.length} 条消息`;
    $('btnCopyPeer').style.display = '';
    $('btnCopyPeer').dataset.copy = cur.peer;

    const ordered = cur.items.slice().reverse();
    const scrollEl = $('chatScroll');
    const wasAtBottom = scrollEl.scrollHeight - scrollEl.scrollTop - scrollEl.clientHeight < 60;
    scrollEl.innerHTML = ordered.map(m => {
      const cls = m.direction === 'outgoing' ? 'out' : 'in';
      return `<div class="msg-row ${cls}">
        <div class="bubble">${esc(m.body)}</div>
        <div class="msg-foot">
          <span>${esc(fmtTime(m.timestamp))} · ${esc(m.status || '')}</span>
          <button class="copy-link" data-copy-msg="${esc(m.id)}">复制</button>
        </div>
      </div>`;
    }).join('');
    if (wasAtBottom) scrollEl.scrollTop = scrollEl.scrollHeight;

    const canSend = canWrite && voOnline;
    $('replyInput').disabled = !canSend;
    $('btnSendReply').disabled = !canSend;
    $('replyHint').textContent = !canWrite
      ? '🔒 当前为仅只读模式（在 iPad「网关」开启「允许写操作」即可直接发短信）'
      : (!voOnline ? '⚠️ VoWiFi 离线，请先在上方拉起 VoWiFi 再发送短信' : smsSegmentHint($('replyInput').value));
  }

  function renderProfiles() {
    const canWrite = !!(state.status && state.status.allow_write);
    const slotStrip = $('slotStrip');
    if (state.slots.length > 1) {
      slotStrip.innerHTML = state.slots.map(sl => `
        <button class="btn sm ${sl.connected ? 'primary' : ''}" data-slot="${esc(sl.name)}" ${(!canWrite && !sl.connected) ? 'disabled' : ''}>
          🔌 ${esc(sl.display_name || sl.name)}${sl.active_title ? ' · ' + esc(sl.active_title) : ''}
        </button>
      `).join('');
    } else {
      slotStrip.innerHTML = '';
    }

    if (!state.profiles.length) {
      $('profileGrid').innerHTML = '<div class="empty">当前未读取到 eSIM Profile（请确认 USB 读卡器已插卡）</div>';
      return;
    }

    $('profileGrid').innerHTML = state.profiles.map(p => {
      const activeCls = p.enabled ? 'active-card' : '';
      const subParts = [p.provider, p.phone, p.country, p.note].filter(Boolean);
      const actions = p.enabled
        ? `<span class="pill green"><span class="dot"></span>当前启用中</span>`
        : (canWrite
            ? `<button class="btn sm" data-switch="${esc(p.iccid)}" data-autovo="0">切换至此卡</button>
               <button class="btn primary sm" data-switch="${esc(p.iccid)}" data-autovo="1">⚡ 切卡并拉 VoWiFi</button>`
            : `<span class="conv-meta">只读模式不可切卡</span>`);
      return `<div class="pcard ${activeCls}">
        <div class="pcard-top">
          <div class="pflag">${esc(p.flag || '📶')}</div>
          <div class="pinfo">
            <div class="ptitle">${esc(p.title)} <span class="pill">#${p.index}</span></div>
            <div class="psub">${esc(subParts.join(' · ') || 'eSIM Profile')}</div>
            <div class="piccid mono" data-copy-iccid="${esc(p.iccid)}" title="点击复制 ICCID">📋 ${esc(p.iccid)}</div>
          </div>
        </div>
        <div class="pcard-foot">${actions}</div>
      </div>`;
    }).join('');
  }

  function renderCalls() {
    if (!state.calls.length) {
      $('callList').innerHTML = '<div class="empty">暂无通话记录</div>';
      return;
    }
    const dirMeta = {
      incoming: { icon: '↙', label: '呼入', cls: '' },
      outgoing: { icon: '↗', label: '呼出', cls: '' },
      missed: { icon: '✕', label: '未接', cls: 'missed' }
    };
    $('callList').innerHTML = state.calls.map(c => {
      const dm = dirMeta[c.direction] || dirMeta.outgoing;
      const name = c.contact_name ? `${c.contact_name} · ${c.number}` : c.number;
      const dur = c.duration_seconds > 0
        ? `${Math.floor(c.duration_seconds/60)}:${String(c.duration_seconds%60).padStart(2,'0')}`
        : (c.direction === 'missed' ? '未接' : '未接通');
      return `<div class="call-row">
        <div class="call-left">
          <div class="call-ico ${dm.cls}">${dm.icon}</div>
          <div style="min-width:0">
            <div style="font-size:14px;font-weight:700">${esc(name)}</div>
            <div class="conv-meta">${dm.label} · ${esc(dur)}${c.local_line ? ' · ' + esc(c.local_line) : ''}</div>
          </div>
        </div>
        <div style="display:flex;align-items:center;gap:8px;flex-shrink:0">
          <span class="conv-time">${esc(fmtTime(c.timestamp))}</span>
          <button class="btn sm" data-copy-num="${esc(c.number)}">复制</button>
        </div>
      </div>`;
    }).join('');
  }

  function renderLogs() {
    const src = state.logSrc === 'reader' ? state.logs.reader : state.logs.vowifi;
    const q = $('logFilter').value.trim().toLowerCase();
    const filtered = q ? src.filter(l => l.toLowerCase().includes(q)) : src;
    const box = $('logBox');
    box.textContent = filtered.length ? filtered.join('\n') : '暂无匹配日志';
    box.scrollTop = box.scrollHeight;
  }

  // Event listeners
  $('btnToggleTok').addEventListener('click', () => {
    const inp = $('tok');
    inp.type = inp.type === 'password' ? 'text' : 'password';
  });

  async function doConnect() {
    const t = $('tok').value.trim();
    if (!t) { $('authErr').textContent = '请先粘贴 Bearer Token'; return; }
    $('authErr').textContent = '';
    $('btnConnect').disabled = true;
    $('btnConnect').textContent = '连接中…';
    state.token = t;
    try {
      const snap = await api('/api/snapshot', {}, 1);
      sessionStorage.setItem('sd_tok', t);
      state.status = snap.status || null;
      state.profiles = snap.profiles || [];
      state.slots = snap.slots || [];
      state.messages = snap.messages || [];
      state.calls = snap.calls || [];
      state.logs = {
        vowifi: (snap.logs && snap.logs.vowifi) || [],
        reader: (snap.logs && snap.logs.reader) || []
      };
      showApp(true);
      renderAll();
      resetAutoRefresh();
      showToast('✅ 已连接到 SimDeck');
    } catch (e) {
      state.token = '';
      $('authErr').textContent = e.message;
    } finally {
      $('btnConnect').disabled = false;
      $('btnConnect').textContent = '安全连接控制台';
    }
  }

  $('btnConnect').addEventListener('click', doConnect);
  $('tok').addEventListener('keydown', e => { if (e.key === 'Enter') doConnect(); });
  $('btnRefresh').addEventListener('click', () => refreshAll(false));
  $('autoRefresh').addEventListener('change', resetAutoRefresh);
  $('btnLogout').addEventListener('click', () => {
    sessionStorage.removeItem('sd_tok');
    state.token = '';
    $('tok').value = '';
    showApp(false);
    showToast('已退出登录并清除本地 Token');
  });

  // Tabs
  $('tabBar').addEventListener('click', e => {
    const btn = e.target.closest('button[data-tab]');
    if (!btn) return;
    state.activeTab = btn.dataset.tab;
    document.querySelectorAll('.tab').forEach(t => t.classList.toggle('active', t.dataset.tab === state.activeTab));
    document.querySelectorAll('.panel').forEach(p => p.classList.toggle('active', p.id === 'panel-' + state.activeTab));
    if (state.activeTab === 'logs') renderLogs();
  });

  // SMS events
  $('smsSearch').addEventListener('input', renderSMS);
  $('convList').addEventListener('click', e => {
    const item = e.target.closest('button[data-conv]');
    if (!item) return;
    state.selectedConvKey = item.dataset.conv;
    $('smsShell').classList.add('in-thread');
    renderSMS();
  });
  $('btnChatBack').addEventListener('click', () => $('smsShell').classList.remove('in-thread'));
  $('btnCopyPeer').addEventListener('click', () => copyText($('btnCopyPeer').dataset.copy || '', '已复制号码'));
  $('chatScroll').addEventListener('click', e => {
    const btn = e.target.closest('button[data-copy-msg]');
    if (!btn) return;
    const msg = state.messages.find(m => m.id === btn.dataset.copyMsg);
    if (msg) copyText(msg.body, '已复制短信内容');
  });
  $('replyInput').addEventListener('input', () => {
    if (state.status && state.status.allow_write && state.status.vowifi_online) {
      $('replyHint').textContent = smsSegmentHint($('replyInput').value);
    }
  });
  async function sendCurrentReply() {
    const text = $('replyInput').value.trim();
    const convs = buildConversations();
    const cur = convs.find(c => c.key === state.selectedConvKey);
    if (!cur || !text) return;
    $('btnSendReply').disabled = true;
    try {
      await api('/api/sms/send', { method: 'POST', body: JSON.stringify({ to: cur.peer, text }) });
      $('replyInput').value = '';
      showToast('📤 短信已提交发送');
      await refreshAll(true);
    } catch (e) {
      showToast('❌ ' + e.message);
    } finally {
      $('btnSendReply').disabled = false;
    }
  }
  $('btnSendReply').addEventListener('click', sendCurrentReply);
  $('replyInput').addEventListener('keydown', e => {
    if ((e.metaKey || e.ctrlKey) && e.key === 'Enter') sendCurrentReply();
  });

  $('btnMarkRead').addEventListener('click', async () => {
    try {
      await api('/api/sms/mark-read', { method: 'POST' });
      showToast('已全部标为已读');
      await refreshAll(true);
    } catch (e) { showToast('❌ ' + e.message); }
  });

  // New SMS modal
  $('btnNewSMS').addEventListener('click', () => {
    $('newTo').value = '';
    $('newBody').value = '';
    $('newBodyCount').textContent = '0 字';
    $('composeModal').classList.add('open');
    setTimeout(() => $('newTo').focus(), 50);
  });
  $('btnCloseModal').addEventListener('click', () => $('composeModal').classList.remove('open'));
  $('composeModal').addEventListener('click', e => { if (e.target === $('composeModal')) $('composeModal').classList.remove('open'); });
  $('newBody').addEventListener('input', () => { $('newBodyCount').textContent = smsSegmentHint($('newBody').value); });
  $('btnConfirmNewSMS').addEventListener('click', async () => {
    const to = $('newTo').value.trim();
    const text = $('newBody').value.trim();
    if (!to || !text) { showToast('请填写收件人和内容'); return; }
    $('btnConfirmNewSMS').disabled = true;
    try {
      await api('/api/sms/send', { method: 'POST', body: JSON.stringify({ to, text }) });
      $('composeModal').classList.remove('open');
      showToast('📤 短信已提交发送');
      await refreshAll(true);
    } catch (e) {
      showToast('❌ ' + e.message);
    } finally {
      $('btnConfirmNewSMS').disabled = false;
    }
  });

  // VoWiFi & Patrol KPI actions
  document.addEventListener('click', async e => {
    const actBtn = e.target.closest('button[data-act]');
    if (actBtn) {
      const act = actBtn.dataset.act;
      actBtn.disabled = true;
      try {
        if (act === 'vowifi_start') {
          await api('/api/vowifi/start', { method: 'POST' });
          showToast('🚀 已发起 VoWiFi 握手');
        } else if (act === 'vowifi_stop') {
          await api('/api/vowifi/stop', { method: 'POST' });
          showToast('🔌 已断开 VoWiFi');
        } else if (act === 'patrol_start') {
          const r = await api('/api/patrol/start', { method: 'POST' });
          showToast('🛰 ' + (r.message || '已启动多卡巡检'));
        } else if (act === 'patrol_stop') {
          await api('/api/patrol/stop', { method: 'POST' });
          showToast('⏹ 已停止巡检');
        }
        setTimeout(() => refreshAll(true), 800);
      } catch (err) {
        showToast('❌ ' + err.message);
      } finally {
        actBtn.disabled = false;
      }
      return;
    }

    const swBtn = e.target.closest('button[data-switch]');
    if (swBtn) {
      const iccid = swBtn.dataset.switch;
      const autoVo = swBtn.dataset.autovo === '1';
      swBtn.disabled = true;
      const orig = swBtn.textContent;
      swBtn.textContent = autoVo ? '切卡并拉起中…' : '切换中…';
      try {
        await api('/api/profiles/switch', { method: 'POST', body: JSON.stringify({ iccid, auto_vowifi: autoVo }) });
        showToast(autoVo ? '✅ 切卡完成，正在拉起 VoWiFi…' : '✅ 切卡成功');
        await refreshAll(true);
      } catch (err) {
        showToast('❌ ' + err.message);
      } finally {
        swBtn.disabled = false;
        swBtn.textContent = orig;
      }
      return;
    }

    const slotBtn = e.target.closest('button[data-slot]');
    if (slotBtn) {
      const slotName = slotBtn.dataset.slot;
      slotBtn.disabled = true;
      try {
        await api('/api/slots/switch', { method: 'POST', body: JSON.stringify({ slot_name: slotName }) });
        showToast('🔌 已切换读卡器卡槽');
        await refreshAll(true);
      } catch (err) {
        showToast('❌ ' + err.message);
      } finally {
        slotBtn.disabled = false;
      }
      return;
    }

    const copyIccid = e.target.closest('[data-copy-iccid]');
    if (copyIccid) { copyText(copyIccid.dataset.copyIccid, '已复制 ICCID'); return; }

    const copyNum = e.target.closest('button[data-copy-num]');
    if (copyNum) { copyText(copyNum.dataset.copyNum, '已复制号码'); return; }
  });

  // Logs events
  $('btnLogVoWiFi').addEventListener('click', () => {
    state.logSrc = 'vowifi';
    $('btnLogVoWiFi').classList.add('primary');
    $('btnLogReader').classList.remove('primary');
    renderLogs();
  });
  $('btnLogReader').addEventListener('click', () => {
    state.logSrc = 'reader';
    $('btnLogReader').classList.add('primary');
    $('btnLogVoWiFi').classList.remove('primary');
    renderLogs();
  });
  $('logFilter').addEventListener('input', renderLogs);
  $('btnCopyLogs').addEventListener('click', () => copyText($('logBox').textContent || '', '已复制当前日志'));

  // Auto-resume session if token already cached
  if (state.token) {
    $('tok').value = state.token;
    showApp(true);
    refreshAll(true).then(resetAutoRefresh);
  }
})();
</script>
</body>
</html>
"""#
}
