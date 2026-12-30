import Foundation

/// Single-page, zero-dependency, minimalist responsive Web Console for SimDeck Local Gateway.
/// Adapts across PC (>=1024px sidebar), iPad (768-1023px glass header), and iPhone (<768px floating bottom pill).
enum LocalGatewayWebConsole {
    static let html: String = #"""
<!doctype html>
<html lang="zh-CN" translate="no">
<head>
<meta charset="utf-8">
<meta name="google" content="notranslate">
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,viewport-fit=cover">
<meta name="theme-color" content="#f5f6f8">
<link rel="icon" href="data:image/svg+xml,%3Csvg xmlns='http://www.w3.org/2000/svg' viewBox='0 0 32 32'%3E%3Crect width='32' height='32' rx='8' fill='%2318181b'/%3E%3Crect x='9' y='6' width='14' height='20' rx='2' fill='none' stroke='%23fff' stroke-width='2'/%3E%3C/svg%3E">
<title>SimDeck 控制台</title>
<style>
:root{
  --bg:#f5f6f8;
  --surface:#ffffff;
  --surface-2:#f8f9fb;
  --surface-3:#eff1f5;
  --border:#e8ebf0;
  --border-strong:#d6dbe4;
  --text:#18181b;
  --text-2:#52525b;
  --muted:#8a909e;
  --ink:#18181b;
  --ink-text:#ffffff;
  --accent:#2563eb;
  --accent-soft:#eff4ff;
  --accent-text:#1d4ed8;
  --green:#16a34a;
  --green-soft:#eefbf3;
  --green-text:#15803d;
  --amber:#b45309;
  --amber-soft:#fef7e6;
  --red:#dc2626;
  --red-soft:#fef2f2;
  --shadow:0 1px 2px rgba(15,23,42,.04);
  --shadow-lg:0 12px 32px rgba(15,23,42,.11);
  --glass:rgba(255,255,255,.78);
  --modal-bg:rgba(255,255,255,.95);
  --glass-rim-top:rgba(255,255,255,.88);
  --glass-rim-bot:rgba(15,23,42,.06);
  --glass-sheen:rgba(255,255,255,.55);
  --term-bg:#111318;
  --term-text:#d1d5db;
  --radius:14px;
  --ease-out-expo:cubic-bezier(0.16, 1, 0.3, 1);
  --ease-spring:cubic-bezier(0.34, 1.56, 0.64, 1);
  --ease-spring-soft:cubic-bezier(0.22, 1.18, 0.36, 1);
  --ease-in-out:cubic-bezier(0.65, 0, 0.35, 1);
  --ease-press:cubic-bezier(0.2, 0, 0, 1);
}
html[data-theme="dark"]{
  --bg:#0d0f14;
  --surface:#151821;
  --surface-2:#1b1f2a;
  --surface-3:#232836;
  --border:#252a36;
  --border-strong:#343b4d;
  --text:#f4f4f5;
  --text-2:#b4bac8;
  --muted:#7d8596;
  --ink:#f4f4f5;
  --ink-text:#111318;
  --accent:#60a5fa;
  --accent-soft:rgba(96,165,250,.14);
  --accent-text:#93c5fd;
  --green:#22c55e;
  --green-soft:rgba(34,197,94,.13);
  --green-text:#4ade80;
  --amber:#f59e0b;
  --amber-soft:rgba(245,158,11,.14);
  --red:#f87171;
  --red-soft:rgba(248,113,113,.13);
  --shadow:0 1px 3px rgba(0,0,0,.30);
  --shadow-lg:0 16px 40px rgba(0,0,0,.58);
  --glass:rgba(21,24,33,.76);
  --modal-bg:rgba(21,24,33,.95);
  --glass-rim-top:rgba(255,255,255,.16);
  --glass-rim-bot:rgba(0,0,0,.35);
  --glass-sheen:rgba(255,255,255,.13);
  --term-bg:#090b0f;
  --term-text:#cbd5e1;
}
*{box-sizing:border-box;-webkit-tap-highlight-color:transparent}
html,body{margin:0;padding:0;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC","Segoe UI",Roboto,Helvetica,Arial,sans-serif;font-size:14px;line-height:1.45;min-height:100%;-webkit-font-smoothing:antialiased}
button,input,select,textarea{font-family:inherit;font-size:inherit;color:inherit}
.mono{font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace}
.hidden{display:none!important}
.ico{width:16px;height:16px;display:inline-block;vertical-align:-3px;flex:0 0 auto;stroke:currentColor;fill:none;stroke-width:1.75;stroke-linecap:round;stroke-linejoin:round}
.ico-sm{width:14px;height:14px;vertical-align:-2px}
.ico-lg{width:19px;height:19px}

/* Ambient Low-Speed Background (React Bits inspired, ultra-restrained pure CSS) */
.ambient-bg{position:fixed;inset:0;z-index:0;pointer-events:none;overflow:hidden}
.ambient-grid{position:absolute;inset:0;background-image:radial-gradient(rgba(15,23,42,.08) 1px,transparent 1px);background-size:26px 26px;opacity:.45;mask-image:radial-gradient(ellipse 85% 75% at 50% 25%,#000 35%,transparent 100%);-webkit-mask-image:radial-gradient(ellipse 85% 75% at 50% 25%,#000 35%,transparent 100%)}
html[data-theme="dark"] .ambient-grid{background-image:radial-gradient(rgba(255,255,255,.09) 1px,transparent 1px);opacity:.30}
.ambient-orb{position:absolute;border-radius:50%;filter:blur(72px);will-change:transform;opacity:.055}
html[data-theme="dark"] .ambient-orb{opacity:.095}
.orb-a{width:460px;height:460px;top:-140px;left:-80px;background:radial-gradient(circle,var(--accent) 0%,transparent 70%);animation:orbDriftA 30s var(--ease-in-out) infinite alternate}
.orb-b{width:420px;height:420px;bottom:-150px;right:-90px;background:radial-gradient(circle,var(--green) 0%,transparent 70%);animation:orbDriftB 34s var(--ease-in-out) infinite alternate}
@keyframes orbDriftA{0%{transform:translate3d(0,0,0) scale(1)}100%{transform:translate3d(42px,28px,0) scale(1.08)}}
@keyframes orbDriftB{0%{transform:translate3d(0,0,0) scale(1)}100%{transform:translate3d(-38px,-24px,0) scale(1.06)}}

/* Liquid Glass Floating Surface (rdev/liquid-glass-react inspired optical rim + sheen) */
.lg-glass{position:relative;background:var(--glass);backdrop-filter:blur(24px) saturate(185%);-webkit-backdrop-filter:blur(24px) saturate(185%);box-shadow:var(--shadow-lg),inset 0 1px 0 var(--glass-rim-top),inset 0 -1px 0 var(--glass-rim-bot)}
.lg-glass::before{content:"";position:absolute;inset:0;border-radius:inherit;pointer-events:none;background:radial-gradient(240px circle at var(--gx,50%) var(--gy,0%),var(--glass-sheen),transparent 70%);opacity:0;transition:opacity .35s var(--ease-out-expo);z-index:0}
.lg-glass.lg-hover::before{opacity:.85}

/* Login Screen */
.login-wrap{position:relative;z-index:1;min-height:100vh;min-height:100dvh;display:flex;align-items:center;justify-content:center;padding:20px}
.login-card{width:100%;max-width:400px;border:1px solid var(--border);border-radius:22px;padding:28px 24px;animation:cardPopIn .44s var(--ease-out-expo) both}
.login-card>*{position:relative;z-index:1}
@keyframes cardPopIn{from{opacity:0;transform:translateY(14px) scale(.97)}to{opacity:1;transform:none}}
.login-logo{width:44px;height:44px;border-radius:12px;background:var(--ink);color:var(--ink-text);display:flex;align-items:center;justify-content:center;margin-bottom:14px;box-shadow:0 6px 16px rgba(15,23,42,.15)}
.login-title{font-size:20px;font-weight:700;letter-spacing:-.3px;margin:0 0 6px}
.login-sub{color:var(--muted);font-size:13px;margin:0 0 20px}

/* Form Controls */
.field{margin-bottom:14px}
.field label{display:block;font-size:12px;font-weight:600;color:var(--text-2);margin-bottom:6px}
.input,.select,.textarea{width:100%;background:var(--surface-2);border:1px solid var(--border);border-radius:10px;padding:9px 12px;outline:none;transition:border-color .18s var(--ease-out-expo),box-shadow .18s var(--ease-out-expo),background .18s}
.input:focus,.select:focus,.textarea:focus{border-color:var(--accent);box-shadow:0 0 0 3px var(--accent-soft);background:var(--surface)}
.textarea{resize:vertical;min-height:76px}
.hint{font-size:11.5px;color:var(--muted);margin-top:4px}
.check-row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:10px 12px;background:var(--surface-2);border:1px solid var(--border);border-radius:10px;margin-bottom:10px}
.check-row label{margin:0;font-size:13px;font-weight:500;color:var(--text);cursor:pointer}

/* Animate UI Tactile Spring Switch */
.switch{position:relative;width:42px;height:24px;flex:0 0 auto}
.switch input{opacity:0;width:0;height:0}
.slider{position:absolute;inset:0;background:var(--border-strong);border-radius:999px;cursor:pointer;transition:background .24s var(--ease-out-expo),box-shadow .2s}
.slider:before{content:"";position:absolute;width:18px;height:18px;left:3px;top:3px;background:#fff;border-radius:999px;transition:transform .34s var(--ease-spring),width .16s var(--ease-press),left .16s var(--ease-press),background .2s;box-shadow:0 1.5px 4px rgba(0,0,0,.22)}
.switch:active .slider:before{width:23px}
.switch input:checked+.slider{background:var(--ink)}
.switch input:checked+.slider:before{transform:translateX(18px);background:var(--ink-text)}
.switch:active input:checked+.slider:before{transform:translateX(13px)}

/* Minimalist + Animate UI Stateful Buttons */
.btn{position:relative;display:inline-flex;align-items:center;justify-content:center;gap:6px;border:1px solid var(--border);background:var(--surface);color:var(--text);border-radius:9px;padding:7px 13px;font-size:13px;font-weight:500;cursor:pointer;transition:background .16s var(--ease-out-expo),border-color .16s var(--ease-out-expo),transform .14s var(--ease-press),box-shadow .18s var(--ease-out-expo),color .16s;white-space:nowrap}
.btn:hover{background:var(--surface-2);border-color:var(--border-strong)}
.btn:active{transform:scale(.965)}
.btn:disabled{opacity:.52;cursor:not-allowed;transform:none}
.btn-primary{background:var(--ink);border-color:var(--ink);color:var(--ink-text);font-weight:600}
.btn-primary:hover{opacity:.9;background:var(--ink);border-color:var(--ink)}
.btn-soft{background:var(--accent-soft);border-color:transparent;color:var(--accent-text);font-weight:600}
.btn-soft:hover{filter:brightness(.97)}
.btn-green{background:var(--green);border-color:var(--green);color:#fff;font-weight:600}
.btn-green-soft{background:var(--green-soft);border-color:transparent;color:var(--green-text);font-weight:600}
.btn-danger{background:var(--red);border-color:var(--red);color:#fff;font-weight:600}
.btn-danger-soft{background:transparent;border-color:var(--border);color:var(--red)}
.btn-danger-soft:hover{background:var(--red-soft);border-color:transparent}
.btn.is-loading,.btn.is-done{opacity:1;pointer-events:none}
.btn.is-done,.btn.is-done:hover{border-color:rgba(22,163,74,.38);background:var(--green-soft);color:var(--green-text)}
.btn-primary.is-done,.btn-primary.is-done:hover{background:var(--green);border-color:var(--green);color:#fff;opacity:1}
.btn-spin-wrap,.btn-done-wrap{display:inline-flex;align-items:center;justify-content:center;height:16px}
.btn-spinner{width:14px;height:14px;border-radius:50%;border:2px solid currentColor;border-top-color:transparent;animation:btnSpin .65s linear infinite}
@keyframes btnSpin{to{transform:rotate(360deg)}}
.btn-check-svg{animation:checkPop .34s var(--ease-spring) both}
.btn-check-svg polyline{stroke-dasharray:28;stroke-dashoffset:28;animation:checkDraw .28s var(--ease-out-expo) .05s forwards}
@keyframes checkPop{from{transform:scale(.55);opacity:0}to{transform:scale(1);opacity:1}}
@keyframes checkDraw{to{stroke-dashoffset:0}}
.btn-sm{padding:6px 11px;font-size:12.5px;border-radius:8px}
.btn-xs{padding:4px 9px;font-size:12px;border-radius:7px}
.btn-icon{width:34px;height:34px;padding:0;border-radius:9px;color:var(--text-2)}
.btn-block{width:100%}

/* Pills & Badges */
.pill{display:inline-flex;align-items:center;gap:5px;padding:2px 8px;border-radius:999px;font-size:11.5px;font-weight:500;background:var(--surface-3);color:var(--text-2);white-space:nowrap}
.pill.green{background:var(--green-soft);color:var(--green-text);font-weight:600}
.pill.amber{background:var(--amber-soft);color:var(--amber);font-weight:600}
.pill.red{background:var(--red-soft);color:var(--red);font-weight:600}
.pill.blue{background:var(--accent-soft);color:var(--accent-text);font-weight:600}
.dot{width:6px;height:6px;border-radius:50%;background:currentColor;display:inline-block}
.badge{min-width:17px;height:17px;padding:0 5px;border-radius:999px;background:var(--red);color:#fff;font-size:10.5px;font-weight:700;display:inline-flex;align-items:center;justify-content:center}

/* App Shell Layout */
.shell{position:relative;z-index:1;display:flex;min-height:100vh}
.sidebar{width:244px;flex:0 0 244px;background:var(--surface);border-right:1px solid var(--border);display:flex;flex-direction:column;position:sticky;top:0;height:100vh;padding:18px 12px}
.brand{display:flex;align-items:center;gap:10px;padding:2px 8px 16px}
.brand-mark{width:32px;height:32px;border-radius:9px;background:var(--ink);color:var(--ink-text);display:flex;align-items:center;justify-content:center;flex:0 0 auto}
.brand-title{font-size:15.5px;font-weight:700;letter-spacing:-.2px}
.brand-sub{font-size:11px;color:var(--muted)}
.dev-box{background:var(--surface-2);border:1px solid var(--border);border-radius:12px;padding:11px 12px;margin-bottom:14px}
.dev-box-label{font-size:11px;font-weight:600;color:var(--muted);margin-bottom:5px;display:flex;justify-content:space-between;align-items:center}
.dev-name{font-size:13.5px;font-weight:600;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.dev-meta{font-size:11.5px;color:var(--muted);margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.nav-list{position:relative;display:flex;flex-direction:column;gap:2px;flex:1;overflow-y:auto}
.nav-item{position:relative;z-index:1;display:flex;align-items:center;justify-content:space-between;gap:10px;padding:9px 11px;border-radius:10px;border:none;background:transparent;color:var(--text-2);font-weight:500;font-size:13.5px;cursor:pointer;text-align:left;transition:background .16s var(--ease-out-expo),color .16s var(--ease-out-expo),transform .12s var(--ease-press)}
.nav-item:hover{background:var(--surface-2);color:var(--text)}
.nav-item:active{transform:scale(.985)}
.nav-item.active{background:var(--surface-3);color:var(--text);font-weight:600}
.nav-list.has-ind .nav-item.active,.nav-list.has-ind .nav-item.active:hover{background:transparent}
.nav-ind{position:absolute;top:0;left:0;border-radius:10px;background:var(--surface-3);pointer-events:none;z-index:0;opacity:0;will-change:transform,width,height;transition:transform .36s var(--ease-spring-soft),width .36s var(--ease-spring-soft),height .36s var(--ease-spring-soft),opacity .18s ease}
.nav-left{display:flex;align-items:center;gap:9px}
.sidebar-foot{border-top:1px solid var(--border);padding-top:12px;display:flex;flex-direction:column;gap:8px}
.tool-row{display:flex;align-items:center;gap:6px}

/* Top Bar (iPad & iPhone) */
.topbar{display:none;position:sticky;top:0;z-index:40;border-bottom:1px solid var(--border);padding:10px 14px}
.topbar-row{position:relative;z-index:1;display:flex;align-items:center;justify-content:space-between;gap:10px}
.ipad-poll{display:none;width:96px;padding:5px 7px;font-size:12px}
.ipad-tabs{position:relative;z-index:1;display:none;gap:6px;margin-top:10px;overflow-x:auto;padding-bottom:2px;scrollbar-width:none}
.ipad-tabs::-webkit-scrollbar{display:none}
.tab-chip{position:relative;z-index:1;padding:6px 13px;border-radius:999px;border:1px solid var(--border);background:var(--surface);color:var(--text-2);font-size:12.5px;font-weight:500;cursor:pointer;display:inline-flex;align-items:center;gap:6px;white-space:nowrap;transition:color .2s var(--ease-out-expo),border-color .2s var(--ease-out-expo),transform .12s var(--ease-press)}
.tab-chip:active{transform:scale(.96)}
.tab-chip.active{background:var(--ink);border-color:var(--ink);color:var(--ink-text);font-weight:600}
.ipad-tabs.has-ind .tab-chip.active{background:transparent;border-color:transparent}
.chip-ind{position:absolute;top:0;left:0;border-radius:999px;background:var(--ink);pointer-events:none;z-index:0;opacity:0;will-change:transform,width,height;transition:transform .36s var(--ease-spring-soft),width .36s var(--ease-spring-soft),height .36s var(--ease-spring-soft),opacity .18s ease}

/* Main Workspace */
.main{flex:1;min-width:0;padding:22px 26px 36px;max-width:1320px;margin:0 auto;width:100%}
.page-enter{animation:pageFadeUp .34s var(--ease-out-expo) both}
@keyframes pageFadeUp{from{opacity:0;transform:translateY(8px)}to{opacity:1;transform:none}}
.title-blur-in{animation:titleBlurIn .34s var(--ease-out-expo) both}
@keyframes titleBlurIn{from{opacity:0;filter:blur(5px);transform:translateY(5px)}to{opacity:1;filter:blur(0);transform:none}}
.page-head{display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap;margin-bottom:16px}
.page-title{font-size:19px;font-weight:700;margin:0;letter-spacing:-.3px}
.page-sub{font-size:12.5px;color:var(--muted);margin-top:2px}
.head-actions{display:flex;align-items:center;gap:8px;flex-wrap:wrap}

/* Cards & Grids */
.card{background:var(--surface);border:1px solid var(--border);border-radius:var(--radius);padding:18px;box-shadow:var(--shadow);transition:border-color .2s var(--ease-out-expo),box-shadow .22s var(--ease-out-expo)}
.dl-active-card{position:relative;overflow:hidden}
.dl-active-card::after{content:"";position:absolute;top:0;left:0;right:0;height:2px;background:linear-gradient(90deg,transparent,var(--accent),var(--green),transparent);background-size:200% 100%;animation:shimmerSlide 1.8s linear infinite}
.card-head{display:flex;align-items:center;justify-content:space-between;gap:10px;margin-bottom:14px;flex-wrap:wrap}
.card-title{font-size:14px;font-weight:600;display:flex;align-items:center;gap:7px;margin:0;color:var(--text)}
.grid-2{display:grid;grid-template-columns:repeat(2,minmax(0,1fr));gap:14px}
.grid-4{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:10px}
.stack{display:flex;flex-direction:column;gap:14px}
.ro-banner{background:var(--surface);color:var(--text-2);border:1px solid var(--border);border-left:3px solid var(--amber);border-radius:10px;padding:9px 13px;font-size:12.5px;display:flex;align-items:center;gap:8px;margin-bottom:14px}
.net-banner{display:none;align-items:center;justify-content:space-between;gap:10px;background:var(--amber-soft);color:var(--amber);border:1px solid rgba(180,83,9,.22);border-radius:11px;padding:8px 13px;font-size:12.5px;font-weight:500;margin:14px auto 0;max-width:1268px;width:calc(100% - 52px);animation:pageFadeUp .24s var(--ease-out-expo) both}
.net-banner.show{display:flex}
.fail-box{margin-top:12px;padding:10px 12px;border-radius:11px;background:var(--red-soft);border:1px solid rgba(220,38,38,.22);display:flex;flex-direction:column;gap:8px}
.fail-box-head{font-size:12.5px;font-weight:600;color:var(--red)}
.fail-box-acts{display:flex;align-items:center;gap:8px;flex-wrap:wrap}

/* IMS Hero Stepper (5 real handshake stages: resolve/ike/auth/tunnel/ims) */
.ims-title{font-size:21px;font-weight:700;letter-spacing:-.4px;margin:0 0 4px}
.ims-sub{font-size:12.5px;color:var(--muted);margin-bottom:16px}
.stepper{display:grid;grid-template-columns:repeat(5,1fr);gap:4px;position:relative;margin:14px 0 18px}
.step-item{display:flex;flex-direction:column;align-items:center;position:relative;z-index:1}
.step-line{position:absolute;top:12px;left:50%;right:-50%;height:1.5px;background:var(--border-strong);z-index:0;transition:background .38s var(--ease-out-expo)}
.step-item:last-child .step-line{display:none}
.step-item.done .step-line{background:var(--green)}
.step-dot{width:24px;height:24px;border-radius:50%;display:flex;align-items:center;justify-content:center;font-size:11px;font-weight:700;background:var(--surface-3);color:var(--muted);border:1.5px solid var(--border-strong);position:relative;z-index:1;transition:background .28s var(--ease-out-expo),border-color .28s var(--ease-out-expo),color .2s,transform .32s var(--ease-spring)}
.step-item.done .step-dot{background:var(--green);border-color:var(--green);color:#fff}
.step-item.active .step-dot{background:var(--accent);border-color:var(--accent);color:#fff;box-shadow:0 0 0 4px var(--accent-soft)}
.step-item.active .step-dot::after{content:"";position:absolute;inset:-4px;border-radius:50%;border:2px solid var(--accent);opacity:0;animation:stepSonar 1.7s var(--ease-out-expo) infinite}
@keyframes stepSonar{0%{transform:scale(.85);opacity:.65}100%{transform:scale(1.55);opacity:0}}
.step-item.fail .step-dot{background:var(--red);border-color:var(--red);color:#fff}
.step-lbl{font-size:11px;font-weight:500;color:var(--muted);margin-top:6px;text-align:center;transition:color .22s}
.step-item.done .step-lbl,.step-item.active .step-lbl{color:var(--text)}
.step-item.fail .step-lbl{color:var(--red)}
.cap-row{display:flex;align-items:center;justify-content:space-between;gap:8px;padding-top:12px;border-top:1px solid var(--border);flex-wrap:wrap}
.cap-item{display:flex;align-items:center;gap:5px;font-size:12.5px;color:var(--text-2)}
.cap-ok{color:var(--green-text);font-weight:600}
.cap-no{color:var(--muted)}

/* NumberFlow Rolling Digits (fixed em geometry prevents WebKit subpixel clipping) */
.nf{display:inline-flex;align-items:center;font-variant-numeric:tabular-nums;line-height:1.2;vertical-align:baseline}
.nf-col{display:inline-block;height:1.2em;overflow:hidden;position:relative;contain:layout paint}
.nf-strip{display:flex;flex-direction:column;will-change:transform;transition:transform .5s var(--ease-out-expo)}
.nf-strip>span{display:block;flex:0 0 1.2em;height:1.2em;line-height:1.2em;text-align:center}
.nf-char{display:inline-block;height:1.2em;line-height:1.2em;white-space:pre}

/* KV Rows & Shimmer Storage Bar */
.kv{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:7.5px 0;border-bottom:1px solid var(--border);font-size:13px}
.kv:last-child{border-bottom:none}
.kv-k{color:var(--muted);flex:0 0 auto}
.kv-v{font-weight:500;text-align:right;word-break:break-all;display:flex;align-items:center;gap:5px}
.bar-track{height:6px;border-radius:999px;background:var(--surface-3);overflow:hidden;margin-top:6px}
.bar-fill{position:relative;height:100%;border-radius:999px;background:var(--ink);overflow:hidden;transition:width .65s var(--ease-out-expo)}
.bar-fill::after{content:"";position:absolute;inset:0;background:linear-gradient(90deg,transparent,rgba(255,255,255,.35),transparent);background-size:200% 100%;animation:shimmerSlide 2.6s ease-in-out infinite}
@keyframes shimmerSlide{0%{background-position:200% 0}100%{background-position:-200% 0}}

/* Diagnostics KPI & Timeline */
.kpi{background:var(--surface-2);border:1px solid var(--border);border-radius:11px;padding:12px 13px}
.kpi-val{font-size:19px;font-weight:700;letter-spacing:-.3px}
.kpi-lbl{font-size:11.5px;color:var(--muted);margin-top:2px}
.timeline-bar{display:flex;height:11px;border-radius:999px;overflow:hidden;background:var(--surface-3);gap:1px;margin:12px 0 8px}
.tl-seg{height:100%;min-width:4px;transition:opacity .15s}
.tl-seg:hover{opacity:.8}
.tl-seg.online{background:var(--green)}
.tl-seg.connecting{background:var(--amber)}
.tl-seg.disconnected{background:var(--red)}
.tl-seg.offline{background:#cbd5e1}
html[data-theme="dark"] .tl-seg.offline{background:#3f4758}
.tl-legend{display:flex;align-items:center;gap:14px;font-size:11.5px;color:var(--muted);flex-wrap:wrap}
.tl-events{margin-top:10px;display:flex;flex-direction:column;gap:5px}
.tl-evt{display:flex;align-items:center;justify-content:space-between;gap:10px;padding:7px 10px;border-radius:9px;background:var(--surface-2);font-size:12px}

/* eSIM Profile List + dnd kit Pointer Sorting */
.profile-list{display:flex;flex-direction:column;border:1px solid var(--border);border-radius:var(--radius);overflow:hidden;background:var(--surface);box-shadow:var(--shadow)}
.profile-list.is-dragging-list{user-select:none;-webkit-user-select:none}
.profile-list.is-dragging-list .prof-row:hover{background:var(--surface)}
.prof-row{display:flex;align-items:center;justify-content:space-between;gap:12px;padding:13px 15px;border-bottom:1px solid var(--border);background:var(--surface);transition:background .15s,opacity .18s}
.prof-row:last-child{border-bottom:none}
.prof-row:hover{background:var(--surface-2)}
.prof-row.enabled{background:linear-gradient(90deg,rgba(22,163,74,.045),transparent 52%)}
.prof-row.is-drag-ghost{opacity:.24;background:var(--surface-2)}
.prof-lead{display:flex;align-items:center;gap:10px;min-width:0;flex:1}
.drag-handle{display:inline-flex;align-items:center;justify-content:center;width:24px;height:30px;border-radius:7px;color:var(--muted);cursor:grab;touch-action:none;flex:0 0 auto;opacity:.58;transition:opacity .16s,background .16s,color .16s}
.drag-handle:hover{opacity:1;background:var(--surface-3);color:var(--text)}
.drag-handle:active{cursor:grabbing}
.drag-overlay{position:fixed;z-index:160;pointer-events:none;border-radius:12px!important;border:1px solid var(--border-strong)!important;background:var(--surface)!important;box-shadow:0 18px 42px rgba(15,23,42,.18),0 2px 8px rgba(15,23,42,.08)!important;will-change:transform}
html[data-theme="dark"] .drag-overlay{box-shadow:0 20px 48px rgba(0,0,0,.62),0 0 0 1px rgba(255,255,255,.08)!important}
.prof-info{min-width:0;flex:1}
.prof-top{display:flex;align-items:center;gap:8px;flex-wrap:wrap}
.prof-name{font-size:14px;font-weight:600}
.prof-meta{font-size:12px;color:var(--muted);margin-top:4px;display:flex;align-items:center;gap:10px;flex-wrap:wrap}
.prof-acts{display:flex;align-items:center;gap:6px;flex-wrap:wrap;justify-content:flex-end}
.copy-btn{border:none;background:transparent;color:var(--muted);cursor:pointer;padding:2px 5px;border-radius:6px;display:inline-flex;align-items:center;gap:3px;transition:background .15s,color .18s,transform .14s var(--ease-press)}
.copy-btn:hover{background:var(--surface-3);color:var(--text)}
.copy-btn:active{transform:scale(.92)}
.copy-btn.copied{color:var(--green-text);background:var(--green-soft)}
.copy-btn.copied svg,.btn.copied svg{animation:checkPop .32s var(--ease-spring) both}
.btn.copied{border-color:rgba(22,163,74,.38);background:var(--green-soft);color:var(--green-text)}

/* SMS Dual Pane */
.sms-shell{display:grid;grid-template-columns:310px minmax(0,1fr);border:1px solid var(--border);border-radius:var(--radius);background:var(--surface);overflow:hidden;height:min(74vh,680px);min-height:460px;box-shadow:var(--shadow)}
.sms-left{border-right:1px solid var(--border);display:flex;flex-direction:column;min-height:0}
.sms-left-top{padding:11px;border-bottom:1px solid var(--border);display:flex;flex-direction:column;gap:8px}
.seg-tabs{position:relative;display:flex;background:var(--surface-3);padding:3px;border-radius:9px;gap:2px}
.seg-btn{position:relative;z-index:1;flex:1;border:none;background:transparent;border-radius:7px;padding:5px 8px;font-size:12px;font-weight:500;color:var(--text-2);cursor:pointer;transition:color .2s var(--ease-out-expo)}
.seg-btn.active{background:var(--surface);color:var(--text);font-weight:600;box-shadow:0 1px 2px rgba(0,0,0,.07)}
.seg-tabs.has-ind .seg-btn.active{background:transparent;box-shadow:none}
.seg-ind{position:absolute;top:0;left:0;border-radius:7px;background:var(--surface);box-shadow:0 1px 3px rgba(0,0,0,.09);pointer-events:none;z-index:0;opacity:0;will-change:transform,width,height;transition:transform .34s var(--ease-spring-soft),width .34s var(--ease-spring-soft),height .34s var(--ease-spring-soft),opacity .18s ease}
.conv-list{flex:1;overflow-y:auto}
.conv-item{padding:11px 14px;border-bottom:1px solid var(--border);cursor:pointer;transition:background .12s}
.conv-item:hover{background:var(--surface-2)}
.conv-item.active{background:var(--surface-3)}
.conv-top{display:flex;align-items:center;justify-content:space-between;gap:8px}
.conv-peer{font-weight:600;font-size:13.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.conv-time{font-size:11px;color:var(--muted);flex:0 0 auto}
.conv-preview{font-size:12px;color:var(--muted);margin-top:3px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis}
.sms-right{display:flex;flex-direction:column;min-height:0;background:var(--surface-2)}
.sms-right-head{padding:11px 16px;background:var(--surface);border-bottom:1px solid var(--border);display:flex;align-items:center;justify-content:space-between;gap:10px}
.sms-back{display:none}
.msg-scroll{flex:1;overflow-y:auto;padding:15px;display:flex;flex-direction:column;gap:10px}
.bubble-row{display:flex;flex-direction:column;max-width:82%}
.bubble-row.in{align-self:flex-start}
.bubble-row.out{align-self:flex-end;align-items:flex-end}
.bubble{padding:10px 13px;border-radius:13px;font-size:13.5px;line-height:1.5;word-break:break-word;white-space:pre-wrap;background:var(--surface);border:1px solid var(--border)}
.bubble-row.out .bubble{background:var(--ink);border-color:var(--ink);color:var(--ink-text)}
.bubble-foot{display:flex;align-items:center;gap:8px;margin-top:4px;font-size:11px;color:var(--muted)}
.sms-compose{padding:11px;background:var(--surface);border-top:1px solid var(--border);display:flex;flex-direction:column;gap:6px}
.compose-row{display:flex;gap:8px;align-items:flex-end}
.compose-meta{display:flex;justify-content:space-between;font-size:11px;color:var(--muted)}

/* Calls & Recordings */
.dial-bar{display:flex;gap:8px;align-items:center;flex-wrap:wrap}
.call-live{background:var(--green-soft);border:1px solid rgba(22,163,74,.25);border-radius:13px;padding:13px 15px;display:flex;align-items:center;justify-content:space-between;gap:12px;flex-wrap:wrap}
.rec-card{background:var(--surface-2);border:1px solid var(--border);border-radius:12px;padding:12px 14px;display:flex;flex-direction:column;gap:8px}
.rec-audio{width:100%;height:36px}
.rec-text{background:var(--surface);border:1px solid var(--border);border-radius:8px;padding:8px 10px;font-size:12.5px;color:var(--text-2);white-space:pre-wrap}

/* Logs Terminal */
.terminal{background:var(--term-bg);color:var(--term-text);border-radius:11px;padding:13px;font-family:ui-monospace,SFMono-Regular,Menlo,Monaco,Consolas,monospace;font-size:12px;line-height:1.55;max-height:460px;overflow:auto;white-space:pre-wrap;word-break:break-word}

/* Modal (Motion Spring Enter/Exit + High-Contrast Specular Rim Surface) */
.modal-backdrop{position:fixed;inset:0;z-index:100;background:rgba(15,23,42,.38);backdrop-filter:blur(6px);-webkit-backdrop-filter:blur(6px);display:flex;align-items:center;justify-content:center;padding:16px;opacity:0;cursor:pointer;transition:opacity .22s var(--ease-out-expo)}
.modal-backdrop.open{opacity:1}
.modal{width:100%;max-width:500px;max-height:88vh;overflow-y:auto;background:var(--modal-bg);backdrop-filter:none;-webkit-backdrop-filter:none;border:1px solid var(--border);border-radius:20px;padding:20px;box-shadow:var(--shadow-lg),inset 0 1px 0 var(--glass-rim-top);transform:translateY(14px) scale(.96);opacity:0;cursor:default;transition:transform .34s var(--ease-out-expo),opacity .22s var(--ease-out-expo)}
.modal.lg-glass::before{display:none}
.modal>*{position:relative;z-index:1}
.modal-backdrop.open .modal{transform:none;opacity:1}
.modal-head{display:flex;align-items:center;justify-content:space-between;margin-bottom:14px}
.modal-title{font-size:15.5px;font-weight:700;margin:0}
.modal-foot{display:flex;justify-content:flex-end;gap:8px;margin-top:16px}

/* Mobile Floating Bottom Tab Bar (Liquid Glass + Sliding Pill) */
.mobile-nav{display:none;position:fixed;left:50%;transform:translateX(-50%);bottom:calc(12px + env(safe-area-inset-bottom));z-index:50;border:1px solid var(--border);border-radius:999px;padding:5px 6px;gap:2px;max-width:calc(100vw - 20px);transition:transform .28s var(--ease-out-expo),opacity .2s ease}
body.kb-open .mobile-nav{transform:translateX(-50%) translateY(96px);opacity:0;pointer-events:none}
.mnav-btn{position:relative;z-index:1;border:none;background:transparent;color:var(--muted);border-radius:999px;padding:6px 12px;display:flex;flex-direction:column;align-items:center;gap:3px;font-size:10.5px;font-weight:600;cursor:pointer;min-width:58px;transition:color .2s var(--ease-out-expo),transform .14s var(--ease-press)}
.mnav-btn:active{transform:scale(.93)}
.mnav-btn.active{background:var(--surface-3);color:var(--text)}
.mobile-nav.has-ind .mnav-btn.active{background:transparent}
.mnav-ind{position:absolute;top:0;left:0;border-radius:999px;background:var(--surface-3);box-shadow:inset 0 1px 0 var(--glass-rim-top);pointer-events:none;z-index:0;opacity:0;will-change:transform,width,height;transition:transform .36s var(--ease-spring-soft),width .36s var(--ease-spring-soft),height .36s var(--ease-spring-soft),opacity .18s ease}
.mnav-dot{position:absolute;top:5px;right:13px;width:6px;height:6px;border-radius:50%;background:var(--red)}

/* Toast */
.toast{position:fixed;top:16px;left:50%;transform:translateX(-50%) translateY(-14px) scale(.96);opacity:0;pointer-events:none;z-index:200;background:var(--ink);color:var(--ink-text);padding:9px 16px;border-radius:999px;font-size:12.5px;font-weight:600;box-shadow:var(--shadow-lg);transition:transform .32s var(--ease-spring-soft),opacity .2s var(--ease-out-expo)}
.toast.show{opacity:1;transform:translateX(-50%) translateY(0) scale(1)}

.empty{text-align:center;color:var(--muted);padding:34px 16px;font-size:13px}

/* Responsive Breakpoints */
@media (max-width:1023px){
  .shell{flex-direction:column}
  .sidebar{display:none}
  .topbar{display:block}
  .ipad-tabs{display:flex}
  .ipad-poll{display:inline-block}
  .main{padding:16px 16px 32px}
  .grid-4{grid-template-columns:repeat(2,minmax(0,1fr))}
  .sms-shell{grid-template-columns:265px minmax(0,1fr)}
}
@media (max-width:767px){
  .ipad-tabs,.ipad-poll{display:none}
  .mobile-nav{display:flex}
  .input,.select,.textarea{font-size:16px}
  .main{padding:12px 12px calc(92px + env(safe-area-inset-bottom))}
  .net-banner{width:calc(100% - 24px);margin-top:10px}
  body.kb-open .main{padding-bottom:12px}
  .grid-2{grid-template-columns:1fr}
  .grid-4{grid-template-columns:repeat(2,minmax(0,1fr))}
  .card{padding:14px}
  .ims-title{font-size:18.5px}
  .btn-xs{min-height:32px;padding:5px 11px}
  .copy-btn{min-width:28px;min-height:28px;justify-content:center}
  .drag-handle{width:30px;height:36px}
  .prof-row{flex-direction:column;align-items:stretch;gap:10px}
  .prof-acts{justify-content:flex-start;gap:8px}
  .sms-shell{grid-template-columns:1fr;height:calc(var(--vvh,100dvh) - 196px - env(safe-area-inset-bottom));min-height:360px}
  body.kb-open .sms-shell.thread-open{height:calc(var(--vvh,100dvh) - 118px);min-height:260px}
  .sms-shell.thread-open .sms-left{display:none}
  .sms-shell:not(.thread-open) .sms-right{display:none}
  .sms-back{display:inline-flex}
  .modal-backdrop{align-items:flex-end;padding:0}
  .modal{border-radius:22px 22px 0 0;max-height:85vh;padding-bottom:calc(20px + env(safe-area-inset-bottom));transform:translateY(34px);opacity:0}
}
@media (prefers-reduced-motion:reduce){
  .ambient-orb,.step-item.active .step-dot::after,.bar-fill::after,.dl-active-card::after,.page-enter,.title-blur-in,.login-card{animation:none!important}
  .nf-strip,.nav-ind,.chip-ind,.mnav-ind,.seg-ind,.slider:before,.modal,.modal-backdrop,.toast{transition-duration:.01ms!important}
}
</style>
</head>
<body class="notranslate" translate="no">
<div class="ambient-bg" aria-hidden="true">
  <div class="ambient-grid"></div>
  <div class="ambient-orb orb-a"></div>
  <div class="ambient-orb orb-b"></div>
</div>
<div id="toast" class="toast"></div>

<!-- Login Screen -->
<div id="loginView" class="login-wrap">
  <div class="login-card lg-glass">
    <div class="login-logo">
      <svg class="ico ico-lg" viewBox="0 0 24 24"><rect x="5" y="2" width="14" height="20" rx="2"/><path d="M9 7h6M9 12h6M9 17h3"/></svg>
    </div>
    <h1 class="login-title title-blur-in">SimDeck 控制台</h1>
    <p class="login-sub">请输入 iPad 端「局域网安全网关」中的 256 位访问令牌登录。</p>
    <div class="field">
      <label for="tokenInput">访问令牌</label>
      <input id="tokenInput" class="input mono" type="password" placeholder="粘贴访问令牌…" autocomplete="current-password">
    </div>
    <div class="check-row">
      <label for="rememberToken">在此浏览器记住令牌（仅限个人设备）</label>
      <label class="switch"><input id="rememberToken" type="checkbox"><span class="slider"></span></label>
    </div>
    <div id="loginErr" class="hint" style="color:var(--red);margin-bottom:10px"></div>
    <button id="loginBtn" class="btn btn-primary btn-block" data-action="login">安全连接</button>
  </div>
</div>

<!-- Main App Shell -->
<div id="appShell" class="shell hidden">
  <!-- PC Left Sidebar -->
  <aside class="sidebar">
    <div class="brand">
      <div class="brand-mark">
        <svg class="ico" viewBox="0 0 24 24"><rect x="5" y="2" width="14" height="20" rx="2"/><path d="M9 7h6M9 12h6M9 17h3"/></svg>
      </div>
      <div>
        <div class="brand-title">SimDeck</div>
        <div class="brand-sub" id="sbVersion">Web Console</div>
      </div>
    </div>

    <div class="dev-box">
      <div class="dev-box-label">
        <span>当前设备</span>
        <span class="pill green" id="sbLivePill"><span class="dot"></span>实时</span>
      </div>
      <div class="dev-name" id="sbDeviceName">未连接读卡器</div>
      <div class="dev-meta" id="sbDeviceMeta">等待同步…</div>
    </div>

    <nav class="nav-list" id="pcNav">
      <button class="nav-item active" data-tab="overview"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><path d="M3 12h4l3-8 4 16 3-8h4"/></svg><span>概览与诊断</span></span></button>
      <button class="nav-item" data-tab="esim"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><path d="M6 2h8l4 4v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z"/><rect x="8" y="11" width="8" height="6" rx="1"/></svg><span>eSIM 管理</span></span><span id="navNotifBadge" class="badge hidden">0</span></button>
      <button class="nav-item" data-tab="sms"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/></svg><span>短信中心</span></span><span id="navSmsBadge" class="badge hidden">0</span></button>
      <button class="nav-item" data-tab="calls"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.8 19.8 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.12 4.18 2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72c.12.96.36 1.9.7 2.81a2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45c.91.34 1.85.58 2.81.7A2 2 0 0 1 22 16.92z"/></svg><span>通话与录音</span></span></button>
      <button class="nav-item" data-tab="config"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><circle cx="12" cy="12" r="3"/><path d="M19.4 15a1.65 1.65 0 0 0 .33 1.82l.06.06a2 2 0 1 1-2.83 2.83l-.06-.06a1.65 1.65 0 0 0-1.82-.33 1.65 1.65 0 0 0-1 1.51V21a2 2 0 1 1-4 0v-.09a1.65 1.65 0 0 0-1-1.51 1.65 1.65 0 0 0-1.82.33l-.06.06a2 2 0 1 1-2.83-2.83l.06-.06a1.65 1.65 0 0 0 .33-1.82 1.65 1.65 0 0 0-1.51-1H3a2 2 0 1 1 0-4h.09a1.65 1.65 0 0 0 1.51-1 1.65 1.65 0 0 0-.33-1.82l-.06-.06a2 2 0 1 1 2.83-2.83l.06.06a1.65 1.65 0 0 0 1.82.33h.08a1.65 1.65 0 0 0 1-1.51V3a2 2 0 1 1 4 0v.09a1.65 1.65 0 0 0 1 1.51 1.65 1.65 0 0 0 1.82-.33l.06-.06a2 2 0 1 1 2.83 2.83l-.06.06a1.65 1.65 0 0 0-.33 1.82v.08a1.65 1.65 0 0 0 1.51 1H21a2 2 0 1 1 0 4h-.09a1.65 1.65 0 0 0-1.51 1z"/></svg><span>配置与策略</span></span></button>
      <button class="nav-item" data-tab="automation"><span class="nav-left"><svg class="ico" viewBox="0 0 24 24"><polyline points="4 17 10 11 4 5"/><line x1="12" y1="19" x2="20" y2="19"/></svg><span>自动化与日志</span></span></button>
    </nav>

    <div class="sidebar-foot">
      <div class="tool-row">
        <button class="btn btn-sm" style="flex:1" data-action="toggle-mask" id="pcMaskBtn" title="隐藏敏感号码与卡号"></button>
        <button class="btn btn-sm" style="flex:1" data-action="toggle-theme" id="pcThemeBtn"></button>
      </div>
      <div class="tool-row">
        <select id="pollSelect" class="select" style="padding:6px 8px;font-size:12px" aria-label="刷新间隔">
          <option value="5000">自动刷新 5s</option>
          <option value="10000" selected>自动刷新 10s</option>
          <option value="30000">自动刷新 30s</option>
          <option value="0">手动刷新</option>
        </select>
        <button class="btn btn-sm btn-icon" data-action="refresh-now" title="立即刷新">
          <svg class="ico" viewBox="0 0 24 24"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>
        </button>
        <button class="btn btn-sm btn-icon" data-action="logout" title="退出登录">
          <svg class="ico" viewBox="0 0 24 24"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></svg>
        </button>
      </div>
    </div>
  </aside>

  <!-- iPad & iPhone Top Bar -->
  <header class="topbar lg-glass">
    <div class="topbar-row">
      <div style="display:flex;align-items:center;gap:9px;min-width:0">
        <div class="brand-mark" style="width:30px;height:30px;border-radius:8px">
          <svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="5" y="2" width="14" height="20" rx="2"/><path d="M9 7h6M9 12h6M9 17h3"/></svg>
        </div>
        <div style="min-width:0">
          <div style="font-weight:700;font-size:14.5px;white-space:nowrap;overflow:hidden;text-overflow:ellipsis" id="tbTitle">SimDeck</div>
          <div style="font-size:11.5px;color:var(--muted)" id="tbSub">正在连接…</div>
        </div>
      </div>
      <div style="display:flex;align-items:center;gap:6px">
        <select id="tbPollSelect" class="select ipad-poll" aria-label="刷新频率">
          <option value="5000">刷新 5s</option>
          <option value="10000" selected>刷新 10s</option>
          <option value="30000">刷新 30s</option>
          <option value="0">手动</option>
        </select>
        <button class="btn btn-icon btn-sm" data-action="toggle-mask" id="tbMaskBtn" title="隐私打码"></button>
        <button class="btn btn-icon btn-sm" data-action="toggle-theme" id="tbThemeBtn" title="切换主题"></button>
        <button class="btn btn-icon btn-sm" data-action="refresh-now" title="立即刷新">
          <svg class="ico" viewBox="0 0 24 24"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>
        </button>
        <button class="btn btn-icon btn-sm" data-action="logout" title="退出登录">
          <svg class="ico" viewBox="0 0 24 24"><path d="M9 21H5a2 2 0 0 1-2-2V5a2 2 0 0 1 2-2h4"/><polyline points="16 17 21 12 16 7"/><line x1="21" y1="12" x2="9" y2="12"/></svg>
        </button>
      </div>
    </div>
    <div class="ipad-tabs" id="ipadNav">
      <button class="tab-chip active" data-tab="overview">概览</button>
      <button class="tab-chip" data-tab="esim">eSIM</button>
      <button class="tab-chip" data-tab="sms">短信 <span id="ipadSmsBadge" class="badge hidden">0</span></button>
      <button class="tab-chip" data-tab="calls">通话与录音</button>
      <button class="tab-chip" data-tab="config">配置与策略</button>
      <button class="tab-chip" data-tab="automation">自动化与日志</button>
    </div>
  </header>

  <!-- Dynamic Main Workspace -->
  <div style="flex:1;min-width:0;display:flex;flex-direction:column">
    <div id="netBanner" class="net-banner">
      <span id="netBannerText">网络波动或 Tailscale 正在重连，稍后自动恢复同步…</span>
      <button class="btn btn-xs" data-action="refresh-now">立即重试</button>
    </div>
    <main class="main" id="mainContent"></main>
  </div>
</div>

<!-- iPhone Floating Bottom Pill Navigation -->
<nav id="mobileNav" class="mobile-nav lg-glass hidden" translate="no">
  <button class="mnav-btn active" data-tab="overview">
    <svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M3 12h4l3-8 4 16 3-8h4"/></svg>
    <span>设备</span>
  </button>
  <button class="mnav-btn" data-tab="esim">
    <svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M6 2h8l4 4v14a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2z"/><rect x="8" y="11" width="8" height="6" rx="1"/></svg>
    <span>卡包</span>
    <span id="mNotifDot" class="mnav-dot hidden"></span>
  </button>
  <button class="mnav-btn" data-tab="sms">
    <svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/></svg>
    <span>短信</span>
    <span id="mSmsDot" class="mnav-dot hidden"></span>
  </button>
  <button class="mnav-btn" data-tab="calls">
    <svg class="ico ico-lg" viewBox="0 0 24 24"><path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.8 19.8 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.12 4.18 2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72c.12.96.36 1.9.7 2.81a2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45c.91.34 1.85.58 2.81.7A2 2 0 0 1 22 16.92z"/></svg>
    <span>通话</span>
  </button>
  <button class="mnav-btn" id="mMoreBtn" data-action="open-more-sheet">
    <svg class="ico ico-lg" viewBox="0 0 24 24"><circle cx="12" cy="12" r="1.5"/><circle cx="19" cy="12" r="1.5"/><circle cx="5" cy="12" r="1.5"/></svg>
    <span>更多</span>
  </button>
</nav>

<!-- Reusable Modal Container -->
<div id="modalBackdrop" class="modal-backdrop hidden">
  <div class="modal lg-glass" id="modalBody"></div>
</div>

<script>
(function(){
  'use strict';

  const ICONS = {
    eye: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M1 12s4-8 11-8 11 8 11 8-4 8-11 8-11-8-11-8z"/><circle cx="12" cy="12" r="3"/></svg>',
    eyeOff: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M17.94 17.94A10.07 10.07 0 0 1 12 20c-7 0-11-8-11-8a18.45 18.45 0 0 1 5.06-5.94"/><path d="M9.9 4.24A9.12 9.12 0 0 1 12 4c7 0 11 8 11 8a18.5 18.5 0 0 1-2.16 3.19"/><line x1="1" y1="1" x2="23" y2="23"/></svg>',
    sun: '<svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="12" cy="12" r="4"/><path d="M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41"/></svg>',
    moon: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z"/></svg>',
    copy: '<svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="9" y="9" width="13" height="13" rx="2"/><path d="M5 15H4a2 2 0 0 1-2-2V4a2 2 0 0 1 2-2h9a2 2 0 0 1 2 2v1"/></svg>',
    plus: '<svg class="ico ico-sm" viewBox="0 0 24 24"><line x1="12" y1="5" x2="12" y2="19"/><line x1="5" y1="12" x2="19" y2="12"/></svg>',
    bell: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9"/><path d="M13.73 21a2 2 0 0 1-3.46 0"/></svg>',
    refresh: '<svg class="ico ico-sm" viewBox="0 0 24 24"><polyline points="23 4 23 10 17 10"/><path d="M20.49 15a9 9 0 1 1-2.12-9.36L23 10"/></svg>',
    swap: '<svg class="ico ico-sm" viewBox="0 0 24 24"><polyline points="17 1 21 5 17 9"/><path d="M3 11V9a4 4 0 0 1 4-4h14"/><polyline points="7 23 3 19 7 15"/><path d="M21 13v2a4 4 0 0 1-4 4H3"/></svg>',
    zap: '<svg class="ico ico-sm" viewBox="0 0 24 24"><polygon points="13 2 3 14 12 14 11 22 21 10 12 10 13 2"/></svg>',
    phone: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M22 16.92v3a2 2 0 0 1-2.18 2 19.8 19.8 0 0 1-8.63-3.07 19.5 19.5 0 0 1-6-6A19.8 19.8 0 0 1 2.12 4.18 2 2 0 0 1 4.11 2h3a2 2 0 0 1 2 1.72c.12.96.36 1.9.7 2.81a2 2 0 0 1-.45 2.11L8.09 9.91a16 16 0 0 0 6 6l1.27-1.27a2 2 0 0 1 2.11-.45c.91.34 1.85.58 2.81.7A2 2 0 0 1 22 16.92z"/></svg>',
    msg: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z"/></svg>',
    play: '<svg class="ico ico-sm" viewBox="0 0 24 24"><polygon points="5 3 19 12 5 21 5 3"/></svg>',
    stop: '<svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="6" y="6" width="12" height="12" rx="1"/></svg>',
    download: '<svg class="ico ico-sm" viewBox="0 0 24 24"><path d="M21 15v4a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2v-4"/><polyline points="7 10 12 15 17 10"/><line x1="12" y1="15" x2="12" y2="3"/></svg>',
    lock: '<svg class="ico ico-sm" viewBox="0 0 24 24"><rect x="3" y="11" width="18" height="11" rx="2"/><path d="M7 11V7a5 5 0 0 1 10 0v4"/></svg>',
    check: '<svg class="ico ico-sm" viewBox="0 0 24 24"><polyline points="20 6 9 17 4 12"/></svg>',
    close: '<svg class="ico ico-sm" viewBox="0 0 24 24"><line x1="18" y1="6" x2="6" y2="18"/><line x1="6" y1="6" x2="18" y2="18"/></svg>',
    grip: '<svg class="ico ico-sm" viewBox="0 0 24 24"><circle cx="9" cy="6" r="1.4" fill="currentColor" stroke="none"/><circle cx="15" cy="6" r="1.4" fill="currentColor" stroke="none"/><circle cx="9" cy="12" r="1.4" fill="currentColor" stroke="none"/><circle cx="15" cy="12" r="1.4" fill="currentColor" stroke="none"/><circle cx="9" cy="18" r="1.4" fill="currentColor" stroke="none"/><circle cx="15" cy="18" r="1.4" fill="currentColor" stroke="none"/></svg>'
  };

  function loadSavedOrder(){
    try{
      const raw = JSON.parse(localStorage.getItem('simdeck.esimOrder') || '[]');
      return Array.isArray(raw) ? raw.map(String) : [];
    }catch(_){ return []; }
  }

  const STATE = {
    token: '',
    sessionGen: 0,
    busyActions: 0,
    tab: 'overview',
    lastRenderedTab: '',
    theme: localStorage.getItem('simdeck.theme') || 'light',
    mask: localStorage.getItem('simdeck.mask') === '1',
    pollMs: parseInt(localStorage.getItem('simdeck.poll') || '10000', 10),
    pollTimer: null,
    tickTimer: null,
    inFlight: false,
    pendingRefresh: false,
    lastSyncAt: 0,
    snap: null,
    smsFilter: 'all',
    smsSearch: '',
    selectedConversation: null,
    mobileThreadOpen: false,
    smsDrafts: {},
    newSMS: {to:'', text:'', line:''},
    smsPending: new Map(),
    smsRetry: new Map(),
    callsSubTab: 'history',
    activeAudioURL: null,
    playingRecId: null,
    dialDraft: '',
    logSource: 'vowifi',
    logFilter: '',
    configDirty: false,
    editingPolicyKey: '',
    s5TestResult: null,
    composing: false,
    activeModal: '',
    backdropPressInsideModal: false,
    modalCloseTimer: null,
    notifFilter: 'all',
    notifConfirmClearAll: false,
    notifBusyText: '',
    nfCache: {},
    esimOrder: loadSavedOrder(),
    isDragging: false,
    cancelDrag: null,
    lastBadgeSig: '',
    syncFails: 0,
    segFrom: {}
  };

  const $ = (id) => document.getElementById(id);

  function esc(v){
    return String(v == null ? '' : v)
      .replace(/&/g,'&amp;')
      .replace(/</g,'&lt;')
      .replace(/>/g,'&gt;')
      .replace(/"/g,'&quot;')
      .replace(/'/g,'&#39;');
  }

  function maskStr(s, head, tail){
    const str = String(s || '');
    if(!STATE.mask || !str) return str;
    if(str.length <= (head + tail + 2)){
      if(str.length <= 4) return '••••';
      return str.slice(0, 2) + '•••' + str.slice(-2);
    }
    return str.slice(0, head) + '•••' + str.slice(-tail);
  }

  function maskTitle(s){
    const str = String(s || '');
    if(!STATE.mask || !str) return str;
    return str.replace(/\+?\d[\d\s\-()]{6,}\d/g, m => {
      const compact = m.replace(/[\s\-()]+/g, '');
      if(compact.length <= 7) return '••••••';
      if(compact.length <= 10) return compact.slice(0, 2) + '•••' + compact.slice(-2);
      return compact.slice(0, 4) + '•••' + compact.slice(-4);
    });
  }

  async function copyText(val){
    const str = String(val || '');
    if(window.isSecureContext && navigator.clipboard && typeof navigator.clipboard.writeText === 'function'){
      try{
        await navigator.clipboard.writeText(str);
        return true;
      }catch(_){}
    }
    try{
      const ta = document.createElement('textarea');
      ta.value = str;
      ta.setAttribute('readonly', '');
      ta.style.position = 'fixed';
      ta.style.left = '-9999px';
      document.body.appendChild(ta);
      ta.select();
      ta.setSelectionRange(0, str.length);
      const ok = document.execCommand('copy');
      ta.remove();
      return !!ok;
    }catch(_){
      return false;
    }
  }

  function toast(msg){
    const el = $('toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(el._t);
    el._t = setTimeout(() => el.classList.remove('show'), 2400);
  }

  // ==================== MOTION & MICRO-INTERACTION ENGINE ====================
  const prefersReducedMotion = () => !!(window.matchMedia && window.matchMedia('(prefers-reduced-motion: reduce)').matches);

  // 8. Bézier Easing (gre/bezier-easing Newton-Raphson solver)
  function cubicBezier(x1, y1, x2, y2){
    const cx = 3 * x1, bx = 3 * (x2 - x1) - cx, ax = 1 - cx - bx;
    const cy = 3 * y1, by = 3 * (y2 - y1) - cy, ay = 1 - cy - by;
    const sx = t => ((ax * t + bx) * t + cx) * t;
    const sy = t => ((ay * t + by) * t + cy) * t;
    const dx = t => (3 * ax * t + 2 * bx) * t + cx;
    return function(x){
      if(x <= 0) return 0;
      if(x >= 1) return 1;
      let t = x;
      for(let i = 0; i < 6; i++){
        const err = sx(t) - x;
        if(Math.abs(err) < 1e-5) break;
        const d = dx(t);
        if(Math.abs(d) < 1e-6) break;
        t -= err / d;
      }
      t = Math.max(0, Math.min(1, t));
      return sy(t);
    };
  }
  const EASE_SPRING_SOFT = cubicBezier(0.22, 1.18, 0.36, 1);

  // 3. NumberFlow (barvian/number-flow zero-dep rolling digits)
  const NF_DIGITS = '<span>0</span><span>1</span><span>2</span><span>3</span><span>4</span><span>5</span><span>6</span><span>7</span><span>8</span><span>9</span>';
  function nfPattern(str){
    return String(str).replace(/[0-9]/g, 'D');
  }
  function nfBuildInner(str){
    let out = '';
    const s = String(str);
    for(let i = 0; i < s.length; i++){
      const ch = s[i];
      if(ch >= '0' && ch <= '9'){
        const d = ch.charCodeAt(0) - 48;
        out += '<span class="nf-col"><span class="nf-strip" data-d="' + d + '" style="transform:translateY(-' + (d * 1.2).toFixed(2) + 'em)">' + NF_DIGITS + '</span></span>';
      } else {
        out += '<span class="nf-char">' + esc(ch) + '</span>';
      }
    }
    return out;
  }
  function nfHTML(str, key, elemId){
    const next = String(str == null ? '' : str);
    const prev = key ? STATE.nfCache[key] : null;
    if(key) STATE.nfCache[key] = next;
    const shouldRoll = !prefersReducedMotion() && prev != null && prev !== next && nfPattern(prev) === nfPattern(next);
    const initial = shouldRoll ? prev : next;
    return '<span' + (elemId ? ' id="' + elemId + '"' : '') + ' class="nf" data-nf-val="' + esc(initial) + '"' +
      (key ? ' data-nf-key="' + esc(key) + '"' : '') +
      (shouldRoll ? ' data-nf-target="' + esc(next) + '"' : '') + '>' +
      nfBuildInner(initial) + '</span>';
  }
  function nfUpdate(el, nextStr){
    if(!el) return;
    const next = String(nextStr == null ? '' : nextStr);
    const prev = el.getAttribute('data-nf-val') || '';
    const key = el.getAttribute('data-nf-key');
    if(key) STATE.nfCache[key] = next;
    if(prev === next) return;
    el.setAttribute('data-nf-val', next);
    if(nfPattern(prev) === nfPattern(next)){
      const strips = el.querySelectorAll('.nf-strip');
      let idx = 0;
      for(let i = 0; i < next.length; i++){
        const ch = next[i];
        if(ch >= '0' && ch <= '9'){
          const strip = strips[idx++];
          if(strip){
            const d = ch.charCodeAt(0) - 48;
            if(strip.getAttribute('data-d') !== String(d)){
              strip.setAttribute('data-d', String(d));
              strip.style.transform = 'translateY(-' + (d * 1.2).toFixed(2) + 'em)';
            }
          }
        }
      }
    } else {
      el.innerHTML = nfBuildInner(next);
    }
  }
  function flushNumberFlow(){
    const nodes = document.querySelectorAll('#mainContent [data-nf-target]');
    if(!nodes.length) return;
    requestAnimationFrame(() => {
      requestAnimationFrame(() => {
        nodes.forEach(el => {
          const target = el.getAttribute('data-nf-target');
          el.removeAttribute('data-nf-target');
          if(target != null) nfUpdate(el, target);
        });
      });
    });
  }

  // 2. Motion Shared-Layout Sliding Indicators & FLIP Engine
  function syncIndicator(container, activeSel, indClass, instant, fromRect){
    if(!container) return;
    let ind = container.querySelector(':scope > .' + indClass);
    if(!ind){
      ind = document.createElement('span');
      ind.className = indClass;
      ind.setAttribute('aria-hidden', 'true');
      container.insertBefore(ind, container.firstChild);
    }
    container.classList.add('has-ind');
    const active = container.querySelector(activeSel);
    if(!active || active.offsetWidth === 0 || active.offsetHeight === 0){
      ind.style.opacity = '0';
      return;
    }
    const targetX = active.offsetLeft;
    const targetY = active.offsetTop;
    const targetW = active.offsetWidth;
    const targetH = active.offsetHeight;

    if(fromRect && !prefersReducedMotion()){
      ind.style.transition = 'none';
      ind.style.opacity = '1';
      ind.style.width = fromRect.w + 'px';
      ind.style.height = fromRect.h + 'px';
      ind.style.transform = 'translate3d(' + fromRect.x + 'px,' + fromRect.y + 'px,0)';
      void ind.offsetWidth;
      ind.style.transition = '';
      ind.dataset.ready = '1';
      ind.style.width = targetW + 'px';
      ind.style.height = targetH + 'px';
      ind.style.transform = 'translate3d(' + targetX + 'px,' + targetY + 'px,0)';
      return;
    }

    const snap = instant || !ind.dataset.ready || prefersReducedMotion();
    if(snap) ind.style.transition = 'none';
    ind.style.opacity = '1';
    ind.style.width = targetW + 'px';
    ind.style.height = targetH + 'px';
    ind.style.transform = 'translate3d(' + targetX + 'px,' + targetY + 'px,0)';
    if(snap){
      void ind.offsetWidth;
      ind.style.transition = '';
      ind.dataset.ready = '1';
    }
  }
  function captureSegRect(segId){
    const container = document.querySelector('.seg-tabs[data-seg-id="' + segId + '"]');
    if(!container) return;
    const active = container.querySelector('.seg-btn.active');
    if(!active || !active.offsetWidth) return;
    STATE.segFrom[segId] = { x: active.offsetLeft, y: active.offsetTop, w: active.offsetWidth, h: active.offsetHeight };
  }
  function syncNavIndicators(instant){
    syncIndicator($('pcNav'), '.nav-item.active', 'nav-ind', instant);
    syncIndicator($('ipadNav'), '.tab-chip.active', 'chip-ind', instant);
    syncIndicator($('mobileNav'), '.mnav-btn.active', 'mnav-ind', instant);
  }
  function syncSegIndicators(instant){
    document.querySelectorAll('#mainContent .seg-tabs').forEach(seg => {
      const id = seg.getAttribute('data-seg-id') || '';
      const from = id ? STATE.segFrom[id] : null;
      if(id && from) delete STATE.segFrom[id];
      syncIndicator(seg, '.seg-btn.active', 'seg-ind', instant && !from, from);
    });
  }
  function syncAllIndicators(instant){
    syncNavIndicators(instant);
    syncSegIndicators(instant);
  }
  function flipCapture(elements){
    const map = new Map();
    elements.forEach(el => map.set(el, el.getBoundingClientRect()));
    return map;
  }
  function flipPlay(beforeMap, durationMs, easing){
    if(prefersReducedMotion()) return;
    beforeMap.forEach((first, el) => {
      const last = el.getBoundingClientRect();
      const dx = first.left - last.left;
      const dy = first.top - last.top;
      if(Math.abs(dx) < 0.5 && Math.abs(dy) < 0.5) return;
      el.style.transition = 'none';
      el.style.transform = 'translate3d(' + dx + 'px,' + dy + 'px,0)';
      void el.offsetWidth;
      el.style.transition = 'transform ' + (durationMs || 260) + 'ms ' + (easing || 'var(--ease-spring-soft)');
      el.style.transform = '';
      clearTimeout(el._flipT);
      el._flipT = setTimeout(() => { el.style.transition = ''; }, (durationMs || 260) + 40);
    });
  }

  // 5. Animate UI Stateful Buttons + 7. Magic UI Copy Morph
  function setBtnLoading(btn){
    if(!btn || btn.tagName !== 'BUTTON') return;
    clearTimeout(btn._stateT);
    if(btn._origHTML === undefined) btn._origHTML = btn.innerHTML;
    btn.style.minWidth = btn.offsetWidth + 'px';
    btn.disabled = true;
    btn.classList.remove('is-done');
    btn.classList.add('is-loading');
    btn.innerHTML = '<span class="btn-spin-wrap"><span class="btn-spinner"></span></span>';
  }
  function setBtnDone(btn){
    if(!btn || btn.tagName !== 'BUTTON' || !document.body.contains(btn)) return;
    clearTimeout(btn._stateT);
    btn.classList.remove('is-loading');
    btn.classList.add('is-done');
    btn.innerHTML = '<span class="btn-done-wrap"><svg class="ico ico-sm btn-check-svg" viewBox="0 0 24 24"><polyline points="20 6 9 17 4 12"/></svg></span>';
    btn._stateT = setTimeout(() => resetBtn(btn), 850);
  }
  function resetBtn(btn){
    if(!btn || btn.tagName !== 'BUTTON') return;
    clearTimeout(btn._stateT);
    btn.classList.remove('is-loading', 'is-done');
    if(btn._origHTML !== undefined){
      btn.innerHTML = btn._origHTML;
      delete btn._origHTML;
    }
    btn.style.minWidth = '';
    btn.disabled = false;
    syncSendControls();
  }
  function flashCopyBtn(btn){
    if(!btn) return;
    clearTimeout(btn._copyT);
    if(btn._copyOrig === undefined) btn._copyOrig = btn.innerHTML;
    const hasLabel = (btn.textContent || '').trim().length > 0;
    btn.classList.add('copied');
    btn.innerHTML = ICONS.check + (hasLabel ? '<span>已复制</span>' : '');
    btn._copyT = setTimeout(() => {
      btn.classList.remove('copied');
      if(btn._copyOrig !== undefined){
        btn.innerHTML = btn._copyOrig;
        delete btn._copyOrig;
      }
    }, 1500);
  }

  // 4. dnd kit Order Persistence
  function applySavedProfileOrder(profiles){
    if(!STATE.esimOrder.length || profiles.length <= 1) return profiles;
    const rank = new Map();
    STATE.esimOrder.forEach((id, i) => rank.set(String(id), i));
    return profiles.slice().sort((a, b) => {
      const ra = rank.has(String(a.iccid)) ? rank.get(String(a.iccid)) : 9999;
      const rb = rank.has(String(b.iccid)) ? rank.get(String(b.iccid)) : 9999;
      return ra - rb;
    });
  }

  function fmtTime(iso){
    if(!iso) return '';
    const d = new Date(iso);
    if(isNaN(d.getTime())) return '';
    const now = new Date();
    const sameDay = d.toDateString() === now.toDateString();
    const hh = String(d.getHours()).padStart(2,'0');
    const mm = String(d.getMinutes()).padStart(2,'0');
    if(sameDay) return hh + ':' + mm;
    return (d.getMonth()+1) + '/' + d.getDate() + ' ' + hh + ':' + mm;
  }

  function fmtHMS(sec){
    const s = Math.max(0, Math.floor(sec || 0));
    const h = Math.floor(s / 3600);
    const m = Math.floor((s % 3600) / 60);
    const r = s % 60;
    return [h,m,r].map(x => String(x).padStart(2,'0')).join(':');
  }

  function fmtDur(sec){
    const s = Math.max(0, Math.floor(sec || 0));
    if(s < 60) return s + '秒';
    const m = Math.floor(s / 60), r = s % 60;
    if(m < 60) return m + '分' + (r ? r + '秒' : '');
    const h = Math.floor(m / 60);
    return h + '时' + (m % 60) + '分';
  }

  function fmtLatency(sec){
    if(typeof sec !== 'number' || sec <= 0) return '--';
    return sec >= 1 ? (sec.toFixed(2) + ' s') : (Math.round(sec * 1000) + ' ms');
  }

  function applyTheme(){
    document.documentElement.setAttribute('data-theme', STATE.theme);
    const meta = document.querySelector('meta[name="theme-color"]');
    if(meta) meta.setAttribute('content', STATE.theme === 'dark' ? '#0d0f14' : '#f5f6f8');
    const isDark = STATE.theme === 'dark';
    if($('pcThemeBtn')) $('pcThemeBtn').innerHTML = (isDark ? ICONS.sun : ICONS.moon) + '<span>' + (isDark ? '亮色' : '暗色') + '</span>';
    if($('tbThemeBtn')) $('tbThemeBtn').innerHTML = isDark ? ICONS.sun : ICONS.moon;
  }

  function applyMaskBtn(){
    if($('pcMaskBtn')) $('pcMaskBtn').innerHTML = (STATE.mask ? ICONS.eyeOff : ICONS.eye) + '<span>' + (STATE.mask ? '已打码' : '打码') + '</span>';
    if($('tbMaskBtn')) $('tbMaskBtn').innerHTML = STATE.mask ? ICONS.eyeOff : ICONS.eye;
  }

  function syncPollSelectors(){
    const v = String(STATE.pollMs);
    if($('pollSelect')) $('pollSelect').value = v;
    if($('tbPollSelect')) $('tbPollSelect').value = v;
  }

  function releaseAudioPlayer(){
    if(STATE.activeAudioURL){
      URL.revokeObjectURL(STATE.activeAudioURL);
      STATE.activeAudioURL = null;
    }
    STATE.playingRecId = null;
  }

  function hasMountedAudioPlayer(){
    return !!($('activeRecAudio') || document.querySelector('.rec-audio'));
  }

  async function api(method, path, body, timeoutMs){
    const effectiveTimeout = (typeof timeoutMs === 'number' && timeoutMs > 0)
      ? timeoutMs
      : ((method === 'GET' && (path === '/api/snapshot' || path === '/api/status')) ? 12000 : (method === 'GET' ? 12000 : 60000));
    const maxAttempts = (method === 'GET') ? 2 : 1;
    const reqGen = STATE.sessionGen;
    for(let attempt = 1; attempt <= maxAttempts; attempt++){
      const opts = {
        method,
        headers: { 'Authorization': 'Bearer ' + STATE.token },
        cache: 'no-store'
      };
      if(body !== undefined){
        opts.headers['Content-Type'] = 'application/json';
        opts.body = JSON.stringify(body);
      }
      let controller = null;
      let timer = null;
      if(typeof AbortController !== 'undefined'){
        controller = new AbortController();
        opts.signal = controller.signal;
        timer = setTimeout(() => controller.abort(), effectiveTimeout);
      }
      try{
        const resp = await fetch(path, opts);
        const text = await resp.text();
        let data = {};
        try { data = text ? JSON.parse(text) : {}; } catch(_) {}
        if(resp.status === 401){
          throw Object.assign(new Error('令牌无效或已轮换，请重新登录'), { status: 401, data });
        }
        if(resp.status === 429){
          const waitSec = (data.retry_after_seconds != null) ? data.retry_after_seconds : 120;
          throw Object.assign(new Error('失败次数过多，已锁定 ' + waitSec + ' 秒'), { status: 429, data });
        }
        if(!resp.ok){
          throw Object.assign(new Error(data.error || ('请求失败 (' + resp.status + ')')), { status: resp.status, data });
        }
        return data;
      }catch(err){
        if(err && err.name === 'AbortError'){
          throw Object.assign(new Error('请求超时，请检查网络连接'), { isTimeout: true });
        }
        const isTransientNetErr = !err || (err.status == null && !err.isTimeout);
        if(attempt < maxAttempts && isTransientNetErr && reqGen === STATE.sessionGen){
          await new Promise(r => setTimeout(r, 350));
          continue;
        }
        throw err;
      }finally{
        if(timer !== null) clearTimeout(timer);
      }
    }
  }

  function updateNetHealthUI(){
    const offline = STATE.syncFails >= 1;
    const pill = $('sbLivePill');
    if(pill){
      pill.className = offline ? 'pill amber' : 'pill green';
      pill.innerHTML = '<span class="dot"></span>' + (offline ? '重连中' : '实时');
    }
    const syncPill = $('liveSyncPill');
    if(syncPill){
      syncPill.className = offline ? 'pill amber' : 'pill green';
    }
    const banner = $('netBanner');
    if(banner){
      banner.classList.toggle('show', STATE.syncFails >= 2);
      const txt = $('netBannerText');
      if(txt && STATE.syncFails >= 2){
        txt.textContent = '连接网关暂时中断（已尝试 ' + STATE.syncFails + ' 次），切网或 Tailscale 恢复后将自动续连…';
      }
    }
  }

  async function fetchSnapshot(silent){
    if(!STATE.token) return false;
    if(STATE.inFlight){
      STATE.pendingRefresh = true;
      return true;
    }
    const gen = STATE.sessionGen;
    STATE.inFlight = true;
    let ok = false;
    try{
      const data = await api('GET', '/api/snapshot');
      if(gen !== STATE.sessionGen || !STATE.token) return false;
      const wasOffline = STATE.syncFails >= 2;
      STATE.syncFails = 0;
      STATE.snap = data;
      syncSendControls();
      STATE.lastSyncAt = Date.now();
      ok = true;
      updateNetHealthUI();
      if(wasOffline) toast('网关连接已恢复同步');
      updateChrome();
      const activeEl = document.activeElement;
      const skipConfig = STATE.tab === 'config' && (
        STATE.configDirty ||
        Boolean(activeEl && activeEl.closest && activeEl.closest('#cfgForm'))
      );
      const skipAudio = STATE.tab === 'calls' && STATE.callsSubTab === 'recordings' && hasMountedAudioPlayer();
      if(!skipConfig && !skipAudio && STATE.busyActions === 0 && !STATE.isDragging){
        renderTab(true);
      }
      scheduleNextPoll();
    }catch(err){
      if(gen !== STATE.sessionGen || !STATE.token) return false;
      if(err.status === 401){
        doLogout(err.message);
        return false;
      }
      if(err.status === 429){
        clearTimeout(STATE.pollTimer);
        if(!silent) toast(err.message || '请求过于频繁，请稍后重试');
        return false;
      }
      STATE.syncFails++;
      syncSendControls();
      updateNetHealthUI();
      if(!silent) toast(err.message || '同步失败，稍后自动重试');
      scheduleNextPoll(true);
    }finally{
      if(gen === STATE.sessionGen){
        STATE.inFlight = false;
        if(STATE.pendingRefresh && STATE.token){
          STATE.pendingRefresh = false;
          fetchSnapshot(true);
        }
      }
    }
    return ok;
  }

  function scheduleNextPoll(wasError){
    clearTimeout(STATE.pollTimer);
    if(!STATE.token || document.hidden) return;
    const dl = STATE.snap && STATE.snap.download && STATE.snap.download.is_downloading;
    const st = STATE.snap && STATE.snap.status;
    const fast = dl || (st && st.vowifi_running && !st.vowifi_online);
    const interval = fast ? 2200 : (STATE.pollMs || 0);
    if(interval <= 0) return;
    STATE.pollTimer = setTimeout(() => fetchSnapshot(true), wasError ? Math.min(interval * 2, 20000) : interval);
  }

  function startUptimeTicker(){
    clearInterval(STATE.tickTimer);
    STATE.tickTimer = setInterval(() => {
      if(!STATE.snap) return;
      const diag = STATE.snap.diagnostics || {};
      const st = STATE.snap.status || {};
      const upEl = $('liveUptimeText');
      if(upEl && st.vowifi_online && diag.connected_since){
        const since = new Date(diag.connected_since).getTime();
        if(!isNaN(since)){
          nfUpdate(upEl, fmtHMS((Date.now() - since) / 1000));
        }
      }
      const syncEl = $('liveSyncAgo');
      if(syncEl && STATE.lastSyncAt){
        const ago = Math.max(0, Math.floor((Date.now() - STATE.lastSyncAt)/1000));
        syncEl.textContent = ago <= 1 ? '刚刚同步' : (ago + '秒前');
      }
    }, 1000);
  }

  function updateChrome(){
    const st = (STATE.snap && STATE.snap.status) || {};
    const ver = st.app_version ? ('v' + st.app_version + ' · ' + (st.tls_mode || 'HTTP')) : 'Web Console';
    if($('sbVersion')) $('sbVersion').textContent = ver;
    const profLabel = maskTitle(st.active_profile || st.slot_display_name || 'USB 读卡器');
    const devName = st.reader_connected ? ((st.active_flag ? st.active_flag + ' ' : '') + profLabel).trim() : '未连接读卡器';
    if($('sbDeviceName')) $('sbDeviceName').textContent = devName;
    if($('sbDeviceMeta')) $('sbDeviceMeta').textContent = st.vowifi_online
      ? ('VoWiFi 已注册' + (st.battery_percent >= 0 ? ' · 电量 ' + st.battery_percent + '%' : ''))
      : (st.vowifi_status || 'VoWiFi 未连接');
    if($('tbTitle')) $('tbTitle').textContent = st.active_profile ? ((st.active_flag ? st.active_flag + ' ' : '') + maskTitle(st.active_profile)).trim() : 'SimDeck';
    if($('tbSub')) $('tbSub').textContent = st.vowifi_online ? 'VoWiFi 已注册' : (st.reader_connected ? '读卡器就绪' : '未连接读卡器');

    const unread = st.unread_sms || 0;
    const notif = st.pending_notifications || 0;
    setBadge('navSmsBadge', unread);
    setBadge('ipadSmsBadge', unread);
    setBadge('navNotifBadge', notif);
    if($('mSmsDot')) $('mSmsDot').classList.toggle('hidden', unread <= 0);
    if($('mNotifDot')) $('mNotifDot').classList.toggle('hidden', notif <= 0);
    const badgeSig = unread + ':' + notif;
    if(STATE.lastBadgeSig && STATE.lastBadgeSig !== badgeSig){
      syncNavIndicators(true);
    }
    STATE.lastBadgeSig = badgeSig;
  }

  function setBadge(id, count){
    const el = $(id);
    if(!el) return;
    if(count > 0){
      el.textContent = count > 99 ? '99+' : String(count);
      el.classList.remove('hidden');
    } else {
      el.classList.add('hidden');
    }
  }

  function setTab(tab){
    if(STATE.cancelDrag) STATE.cancelDrag();
    document.body.classList.remove('kb-open');
    if(STATE.tab === 'calls' && tab !== 'calls') releaseAudioPlayer();
    STATE.tab = tab;
    STATE.configDirty = false;
    document.querySelectorAll('[data-tab]').forEach(el => {
      el.classList.toggle('active', el.getAttribute('data-tab') === tab);
    });
    if($('mMoreBtn')){
      $('mMoreBtn').classList.toggle('active', tab === 'config' || tab === 'automation');
    }
    syncNavIndicators(false);
    renderTab(false);
  }

  function renderTab(isBackgroundRefresh){
    if(!STATE.snap){
      $('mainContent').innerHTML = '<div class="card empty">正在加载设备快照…</div>';
      return;
    }
    const activeEl = document.activeElement;
    const focusId = activeEl && activeEl.id ? activeEl.id : '';

    syncSendControls();
    // Avoid tearing down DOM inputs or active text selections on background poll
    if(isBackgroundRefresh){
      const selTxt = window.getSelection ? String(window.getSelection()).trim() : '';
      if(selTxt.length > 0) return;
      if(STATE.tab === 'sms' && (focusId === 'smsSearchInput' || focusId === 'smsReplyInput')){
        updateSMSListsInPlace();
        return;
      }
      if(STATE.tab === 'automation' && focusId === 'logFilterInput'){
        updateLogsInPlace();
        return;
      }
      if(STATE.tab === 'calls' && focusId === 'dialNumberInput'){
        return;
      }
    }

    if($('dialNumberInput')) STATE.dialDraft = $('dialNumberInput').value;

    const tabChanged = !isBackgroundRefresh && STATE.lastRenderedTab !== STATE.tab;

    switch(STATE.tab){
      case 'overview': renderOverview(); break;
      case 'esim': renderESIM(isBackgroundRefresh); break;
      case 'sms': renderSMS(isBackgroundRefresh); break;
      case 'calls': renderCalls(); break;
      case 'config': renderConfig(); break;
      case 'automation': renderAutomation(isBackgroundRefresh); break;
      default: renderOverview();
    }

    STATE.lastRenderedTab = STATE.tab;

    if(tabChanged && !prefersReducedMotion()){
      const mc = $('mainContent');
      mc.classList.remove('page-enter');
      void mc.offsetWidth;
      mc.classList.add('page-enter');
      const pt = mc.querySelector('.page-title');
      if(pt) pt.classList.add('title-blur-in');
    }

    flushNumberFlow();
    syncSegIndicators(isBackgroundRefresh || tabChanged);

    if($('dialNumberInput') && STATE.dialDraft){
      $('dialNumberInput').value = STATE.dialDraft;
    }
    syncSendControls();
  }

  // ==================== TAB 1: OVERVIEW & DIAGNOSTICS ====================
  function renderOverview(){
    const st = STATE.snap.status || {};
    const diag = STATE.snap.diagnostics || {};
    const slots = STATE.snap.slots || [];
    const stages = ['解析','IKE','鉴权','隧道','IMS'];
    const completed = typeof st.completed_stage === 'number' ? st.completed_stage : -1;
    const activeSt = typeof st.active_stage === 'number' ? st.active_stage : -1;
    const failedSt = typeof st.failed_stage === 'number' ? st.failed_stage : -1;

    let uptimeStr = diag.uptime_text || '00:00:00';
    if(st.vowifi_online && diag.connected_since){
      const since = new Date(diag.connected_since).getTime();
      if(!isNaN(since)) uptimeStr = fmtHMS((Date.now() - since)/1000);
    }

    const stepHtml = stages.map((lbl, idx) => {
      let cls = 'step-item';
      let icon = String(idx + 1);
      if(st.vowifi_online || completed >= 5 || idx <= completed){ cls += ' done'; icon = '✓'; }
      else if(idx === failedSt){ cls += ' fail'; icon = '!'; }
      else if(idx === activeSt){ cls += ' active'; icon = '•'; }
      return '<div class="' + cls + '"><div class="step-line"></div><div class="step-dot">' + icon + '</div><div class="step-lbl">' + lbl + '</div></div>';
    }).join('');

    const imsPill = st.vowifi_online
      ? '<span class="pill green"><span class="dot"></span>已注册</span>'
      : (st.vowifi_running || st.vowifi_reconnecting
        ? '<span class="pill amber"><span class="dot"></span>连接中</span>'
        : '<span class="pill">未连接</span>');

    const segs = diag.segments || [];
    const totalDur = segs.reduce((a,s) => a + Math.max(1, s.duration_seconds || 1), 0) || 1;
    const stateLabel = (stKey, fallback) => {
      if(fallback) return fallback;
      if(stKey === 'online') return '已注册';
      if(stKey === 'connecting') return '握手中';
      if(stKey === 'disconnected') return '已断线';
      return '未启用';
    };
    const tlBars = segs.length
      ? segs.map(s => {
          const pct = Math.max(1.5, ((s.duration_seconds || 1) / totalDur) * 100);
          const lbl = stateLabel(s.state, s.label);
          return '<div class="tl-seg ' + esc(s.state || 'offline') + '" style="width:' + pct.toFixed(2) + '%" title="' + esc(lbl + ' · ' + fmtDur(s.duration_seconds) + (s.detail ? ' · ' + s.detail : '')) + '"></div>';
        }).join('')
      : '<div class="tl-seg offline" style="width:100%" title="暂无历史记录"></div>';

    const recentEvents = segs.slice(-6).reverse().map(s => {
      const badgeCls = s.state === 'online' ? 'green' : (s.state === 'disconnected' ? 'red' : (s.state === 'connecting' ? 'amber' : ''));
      const lbl = stateLabel(s.state, s.label);
      return '<div class="tl-evt"><div style="display:flex;align-items:center;gap:8px;min-width:0"><span class="pill ' + badgeCls + '">' + esc(lbl) + '</span><span style="overflow:hidden;text-overflow:ellipsis;white-space:nowrap">' + esc(s.detail || '状态切换') + '</span></div><span class="mono" style="color:var(--muted);flex:0 0 auto">' + esc(fmtTime(s.started_at)) + ' · ' + esc(fmtDur(s.duration_seconds)) + '</span></div>';
    }).join('');

    const nvKB = typeof st.free_nv_kb === 'number' && st.free_nv_kb >= 0 ? st.free_nv_kb : null;
    const nvPct = nvKB != null ? Math.min(100, Math.max(6, Math.round((nvKB / 1024) * 100))) : 0;

    const slotPills = slots.length > 1
      ? '<div style="display:flex;gap:6px;flex-wrap:wrap;margin-top:10px">' + slots.map(sl =>
          '<button class="btn btn-xs ' + (sl.connected ? 'btn-primary' : '') + '" data-action="switch-slot" data-slot="' + esc(sl.name) + '"' + (!st.allow_write || sl.connected ? ' disabled' : '') + '>' + esc(sl.display_name) + (sl.active_title ? ' · ' + esc(maskTitle(sl.active_title)) : '') + '</button>'
        ).join('') + '</div>'
      : '';

    const roHtml = !st.allow_write ? '<div class="ro-banner">' + ICONS.lock + '<span>当前为仅只读模式，如需启停 VoWiFi、切卡或发短信，请在 iPad 网关页开启「允许写操作」。</span></div>' : '';

    const voBtn = st.vowifi_online || st.vowifi_running || st.vowifi_reconnecting
      ? '<button class="btn btn-danger-soft btn-sm" data-action="vowifi-stop"' + (!st.allow_write ? ' disabled' : '') + '>' + ICONS.stop + '<span>断开 VoWiFi</span></button>'
      : '<button class="btn btn-primary btn-sm" data-action="vowifi-start"' + (!st.allow_write || !st.reader_connected ? ' disabled' : '') + '>' + ICONS.play + '<span>启动 VoWiFi</span></button>';

    const activeTitleDisplay = maskTitle(st.active_profile || st.slot_display_name || 'SimDeck 网关');
    const phoneDisplay = st.phone_number ? maskStr(st.phone_number, 4, 4) : '未知';
    const iccidDisplay = st.active_iccid ? maskStr(st.active_iccid, 6, 4) : '-';
    const eidDisplay = st.eid ? maskStr(st.eid, 6, 4) : '-';

    $('mainContent').innerHTML = roHtml +
      '<div class="page-head">' +
        '<div>' +
          '<h1 class="page-title">' + esc((st.active_flag ? st.active_flag + ' ' : '') + activeTitleDisplay) + '</h1>' +
          '<div class="page-sub">' + esc((st.slot_display_name || '未插卡') + (st.plmn ? ' · PLMN ' + st.plmn : '') + ' · 策略：' + maskTitle(st.policy_label || '全局默认')) + '</div>' +
        '</div>' +
        '<div class="head-actions">' +
          '<span class="pill ' + (STATE.syncFails >= 1 ? 'amber' : 'green') + '" id="liveSyncPill"><span class="dot"></span><span id="liveSyncAgo">' + (STATE.syncFails >= 1 ? '重连中…' : '刚刚同步') + '</span></span>' +
          (st.battery_percent >= 0 ? '<span class="pill">电量 ' + st.battery_percent + '%</span>' : '') +
          (st.auto_stop_in_seconds > 0 ? '<span class="pill">' + fmtDur(st.auto_stop_in_seconds) + '后关停</span>' : '') +
          voBtn +
        '</div>' +
      '</div>' +

      '<div class="stack">' +
        '<div class="grid-2">' +
          '<section class="card">' +
            '<div class="card-head"><h2 class="card-title">IMS / VoWiFi</h2>' + imsPill + '</div>' +
            '<div class="ims-title">' + esc(maskTitle(st.active_profile || '未激活卡片') + ' VoWiFi') + '</div>' +
            '<div class="ims-sub">' + (st.vowifi_online
              ? ('Wi-Fi 接入 · 已连续注册 <strong class="mono">' + nfHTML(uptimeStr, 'uptime', 'liveUptimeText') + '</strong> · 重连 ' + (diag.reconnect_count || 0) + ' 次')
              : esc(st.vowifi_status || '未启动')) + '</div>' +
            '<div class="stepper">' + stepHtml + '</div>' +
            (!st.vowifi_online && !st.vowifi_running && !st.vowifi_reconnecting && failedSt >= 0
              ? '<div class="fail-box">' +
                  '<div class="fail-box-head">在「' + esc(stages[failedSt] || '握手') + '」阶段中断：' + esc(st.vowifi_status || '连接失败') + '</div>' +
                  '<div class="fail-box-acts">' +
                    '<button class="btn btn-xs btn-danger" data-action="vowifi-start"' + (!st.allow_write || !st.reader_connected ? ' disabled' : '') + '>' + ICONS.refresh + '<span>重新连接</span></button>' +
                    '<button class="btn btn-xs" data-tab="automation">查看协议日志</button>' +
                  '</div>' +
                '</div>'
              : '') +
            '<div class="cap-row">' +
              '<div class="cap-item">' + ICONS.phone + '<span>语音</span><span class="' + (st.vowifi_online ? 'cap-ok' : 'cap-no') + '">' + (st.vowifi_online ? '可用' : '不可用') + '</span></div>' +
              '<div class="cap-item">' + ICONS.msg + '<span>短信</span><span class="' + (st.vowifi_online ? 'cap-ok' : 'cap-no') + '">' + (st.vowifi_online ? '可用' : '不可用') + '</span></div>' +
              '<div class="cap-item"><span>号码</span><span class="mono" style="font-weight:600;color:var(--text)">' + esc(phoneDisplay) + '</span></div>' +
            '</div>' +
            (st.tunnel_ip ? '<div class="hint mono" style="margin-top:10px">隧道 ' + esc(st.tunnel_ip) + (st.tunnel_suite ? ' · ' + esc(st.tunnel_suite) : '') + '</div>' : '') +
          '</section>' +

          '<section class="card">' +
            '<div class="card-head"><h2 class="card-title">卡槽与芯片</h2>' +
              '<div style="display:flex;gap:6px;align-items:center">' +
                '<span class="pill ' + (st.reader_connected ? 'green' : '') + '">' + (st.reader_connected ? '卡已就绪' : '未连接') + '</span>' +
                '<button class="btn btn-xs" data-action="reader-refresh"' + (!st.allow_write ? ' disabled' : '') + '>' + ICONS.refresh + '<span>刷新</span></button>' +
              '</div>' +
            '</div>' +
            '<div class="kv"><span class="kv-k">当前激活卡</span><span class="kv-v">' + esc((st.active_flag ? st.active_flag + ' ' : '') + maskTitle(st.active_profile || '无')) + '</span></div>' +
            '<div class="kv"><span class="kv-k">ICCID</span><span class="kv-v mono">' + esc(iccidDisplay) + (st.active_iccid ? '<button class="copy-btn" data-action="copy" data-val="' + esc(st.active_iccid) + '" title="复制">' + ICONS.copy + '</button>' : '') + '</span></div>' +
            '<div class="kv"><span class="kv-k">读卡器</span><span class="kv-v">' + esc(st.slot_display_name || '未检测到 USB CCID') + '</span></div>' +
            '<div class="kv"><span class="kv-k">eUICC EID</span><span class="kv-v mono">' + esc(eidDisplay) + (st.eid ? '<button class="copy-btn" data-action="copy" data-val="' + esc(st.eid) + '" title="复制">' + ICONS.copy + '</button>' : '') + '</span></div>' +
            '<div class="kv"><span class="kv-k">待上报通知</span><span class="kv-v">' + (st.pending_notifications > 0 ? '<span class="pill amber">' + st.pending_notifications + ' 条待处理</span>' : '0 条') + '</span></div>' +
            (nvKB != null ? '<div style="margin-top:8px"><div style="display:flex;justify-content:space-between;font-size:12px"><span style="color:var(--muted)">芯片可用空间</span><strong class="mono">' + nfHTML(nvKB + ' KB', 'nvKB') + (st.free_ram_kb >= 0 ? ' · RAM ' + st.free_ram_kb + ' KB' : '') + '</strong></div><div class="bar-track"><div class="bar-fill" style="width:' + nvPct + '%"></div></div></div>' : '') +
            slotPills +
          '</section>' +
        '</div>' +

        '<section class="card">' +
          '<div class="card-head">' +
            '<h2 class="card-title">VoWiFi 诊断与状态时序</h2>' +
            '<button class="btn btn-xs" data-action="diag-reset"' + (!st.allow_write ? ' disabled' : '') + '>重置统计</button>' +
          '</div>' +
          '<div class="grid-4">' +
            '<div class="kpi"><div class="kpi-val" style="color:var(--green-text)">' + nfHTML(String(diag.success_rate_percent ?? 0) + '%', 'kpiSuccess') + '</div><div class="kpi-lbl">连接成功率 (' + (diag.successful_attempts || 0) + '/' + (diag.total_attempts || 0) + ')</div></div>' +
            '<div class="kpi"><div class="kpi-val">' + nfHTML(fmtLatency(diag.avg_registration_seconds), 'kpiLatency') + '</div><div class="kpi-lbl">平均注册耗时</div></div>' +
            '<div class="kpi"><div class="kpi-val" style="color:' + ((diag.disconnect_count || 0) > 0 ? 'var(--amber)' : 'var(--text)') + '">' + nfHTML((diag.disconnect_count || 0) + ' 次', 'kpiDisconnect') + '</div><div class="kpi-lbl">异常断线次数</div></div>' +
            '<div class="kpi"><div class="kpi-val">' + nfHTML(String(diag.ims_uptime_percent ?? 0) + '%', 'kpiUptime') + '</div><div class="kpi-lbl">24h IMS 在线率</div></div>' +
          '</div>' +
          '<div class="timeline-bar">' + tlBars + '</div>' +
          '<div class="tl-legend"><span><span class="dot" style="color:var(--green)"></span> 已注册</span><span><span class="dot" style="color:var(--amber)"></span> 握手中</span><span><span class="dot" style="color:var(--red)"></span> 断线</span><span><span class="dot" style="color:#94a3b8"></span> 未启用</span></div>' +
          (recentEvents ? '<div class="tl-events">' + recentEvents + '</div>' : '') +
        '</section>' +
      '</div>';
  }

  // ==================== TAB 2: eSIM MANAGER ====================
  function renderESIM(isBackgroundRefresh){
    const st = STATE.snap.status || {};
    const profiles = applySavedProfileOrder(STATE.snap.profiles || []);
    const dl = STATE.snap.download || {};
    const pendingNotif = st.pending_notifications || 0;
    const totalNotif = st.total_notifications || ((STATE.snap.notifications || []).length);
    const notifBadge = pendingNotif > 0 ? (' (' + pendingNotif + ')') : (totalNotif > 0 ? (' (' + totalNotif + ')') : '');
    const ro = !st.allow_write;
    const prevDlTerm = $('dlLogTerm');
    const wasDlNearBottom = !prevDlTerm || ((prevDlTerm.scrollHeight - prevDlTerm.scrollTop - prevDlTerm.clientHeight) <= 48);
    const prevDlTop = prevDlTerm ? prevDlTerm.scrollTop : 0;

    const showDlBanner = dl.is_downloading || Boolean(dl.error) || (dl.success && dl.logs && dl.logs.length > 0);
    const dlBanner = showDlBanner
      ? '<section class="card' + (dl.is_downloading ? ' dl-active-card' : '') + '" style="margin-bottom:14px;border-color:' + (dl.is_downloading ? 'var(--accent)' : (dl.error ? 'var(--red)' : 'var(--green)')) + '">' +
          '<div class="card-head" style="margin-bottom:8px">' +
            '<h3 class="card-title">' + (dl.is_downloading ? '正在写入 eSIM Profile…' : (dl.error ? '写卡失败：' + esc(dl.error) : (dl.refresh_error ? '写卡成功，列表未刷新：' + esc(dl.refresh_error) : '最近 eSIM 写卡成功'))) + '</h3>' +
            (dl.is_downloading ? '<span class="pill blue">实时日志</span>' : '') +
          '</div>' +
          (dl.logs && dl.logs.length ? '<div class="terminal" id="dlLogTerm" style="max-height:170px">' + esc(dl.logs.join('\n')) + '</div>' : '') +
        '</section>'
      : '';

    const rows = profiles.length
      ? '<div class="profile-list" id="esimProfileList">' + profiles.map(p => {
          const disabledAttr = ro ? ' disabled' : '';
          const acts = p.enabled
            ? '<button class="btn btn-xs" data-action="prof-disable" data-iccid="' + esc(p.iccid) + '"' + disabledAttr + '>停用</button>' +
              '<button class="btn btn-xs" data-action="open-rename" data-iccid="' + esc(p.iccid) + '" data-title="' + esc(p.title) + '"' + disabledAttr + '>改名</button>'
            : '<button class="btn btn-xs btn-soft" data-action="prof-switch" data-iccid="' + esc(p.iccid) + '" data-vo="0"' + disabledAttr + '>' + ICONS.swap + '<span>切换</span></button>' +
              '<button class="btn btn-xs btn-green-soft" data-action="prof-switch" data-iccid="' + esc(p.iccid) + '" data-vo="1"' + disabledAttr + '>' + ICONS.zap + '<span>切卡+VoWiFi</span></button>' +
              '<button class="btn btn-xs" data-action="open-rename" data-iccid="' + esc(p.iccid) + '" data-title="' + esc(p.title) + '"' + disabledAttr + '>改名</button>' +
              '<button class="btn btn-xs btn-danger-soft" data-action="open-delete" data-iccid="' + esc(p.iccid) + '" data-title="' + esc(p.title) + '"' + disabledAttr + '>删除</button>';
          const titleClean = (p.title || '').replace(/\s+/g, '');
          const phoneClean = (p.phone || '').replace(/\s+/g, '');
          const showPhone = phoneClean && !titleClean.includes(phoneClean);
          const gripHtml = profiles.length > 1
            ? '<span class="drag-handle" title="按住拖拽调整顺序" aria-label="拖拽排序">' + ICONS.grip + '</span>'
            : '';
          return '<div class="prof-row ' + (p.enabled ? 'enabled' : '') + '" data-iccid="' + esc(p.iccid) + '">' +
            '<div class="prof-lead">' +
              gripHtml +
              '<div class="prof-info">' +
                '<div class="prof-top">' +
                  '<span class="prof-name">' + esc((p.flag ? p.flag + ' ' : '') + maskTitle(p.title)) + '</span>' +
                  (p.enabled ? '<span class="pill green">' + ICONS.check + '已启用</span>' : '<span class="pill">已禁用</span>') +
                  (p.provider && p.provider !== p.title ? '<span style="font-size:12px;color:var(--muted)">' + esc(p.provider) + '</span>' : '') +
                '</div>' +
                '<div class="prof-meta">' +
                  '<span class="mono">' + esc(maskStr(p.iccid, 4, 4)) + '<button class="copy-btn" data-action="copy" data-val="' + esc(p.iccid) + '" title="复制 ICCID">' + ICONS.copy + '</button></span>' +
                  (showPhone ? '<span class="mono">' + esc(maskStr(p.phone, 4, 4)) + '</span>' : '') +
                  (p.note ? '<span>' + esc(p.note) + '</span>' : '') +
                '</div>' +
              '</div>' +
            '</div>' +
            '<div class="prof-acts">' + acts + '</div>' +
          '</div>';
        }).join('') + '</div>'
      : '<div class="card empty">当前读卡器未读取到 eSIM Profile。</div>';

    $('mainContent').innerHTML =
      (ro ? '<div class="ro-banner">' + ICONS.lock + '<span>当前为仅只读模式，切卡 / 写卡 / 改名 / 删除按钮已锁定。</span></div>' : '') +
      '<div class="page-head">' +
        '<div><h1 class="page-title">eSIM 卡包</h1><div class="page-sub">' +
          profiles.length + ' 个 Profile' +
          (st.free_nv_kb >= 0 ? ' · 可用 ' + st.free_nv_kb + ' KB' : '') +
          (st.eid ? ' · EID ' + esc(maskStr(st.eid, 4, 4)) : '') +
          (profiles.length > 1 ? ' · 按住左侧把手可拖拽排序' : '') +
        '</div></div>' +
        '<div class="head-actions">' +
          '<button class="btn btn-primary btn-sm" data-action="open-download"' + (ro || !st.reader_connected ? ' disabled' : '') + '>' + ICONS.plus + '<span>远程写卡</span></button>' +
          '<button class="btn btn-sm" data-action="open-notifications">' + ICONS.bell + '<span>通知' + notifBadge + '</span></button>' +
          '<button class="btn btn-sm" data-action="reader-refresh"' + (ro ? ' disabled' : '') + '>' + ICONS.refresh + '<span>刷新</span></button>' +
        '</div>' +
      '</div>' +
      dlBanner + rows;

    const dlTerm = $('dlLogTerm');
    if(dlTerm){
      dlTerm.scrollTop = (!isBackgroundRefresh || wasDlNearBottom) ? dlTerm.scrollHeight : prevDlTop;
    }
  }

  // ==================== TAB 3: SMS CENTER ====================
  function buildSMSData(){
    const allMsgs = (STATE.snap && STATE.snap.messages) || [];
    const groups = new Map();
    for(const m of allMsgs){
      const key = m.conversation_id || m.id;
      if(!groups.has(key)) groups.set(key, { key, peer: m.peer || '未知发件人', line: m.line_id || '', contact: m.contact_name || '', unread: 0, msgs: [] });
      const g = groups.get(key);
      if(!g.contact && m.contact_name) g.contact = m.contact_name;
      if(m.unread) g.unread++;
      g.msgs.push(m);
    }
    let convs = Array.from(groups.values());
    if(STATE.smsFilter === 'unread') convs = convs.filter(c => c.unread > 0);
    const q = STATE.smsSearch.trim().toLowerCase();
    if(q){
      convs = convs.filter(c =>
        c.peer.toLowerCase().includes(q) ||
        c.contact.toLowerCase().includes(q) ||
        c.msgs.some(m => (m.body || '').toLowerCase().includes(q))
      );
    }
    if(convs.length){
      if(!convs.some(c => c.key === STATE.selectedConversation)){
        STATE.selectedConversation = convs[0].key;
      }
    } else {
      STATE.selectedConversation = null;
    }
    const activeConv = convs.find(c => c.key === STATE.selectedConversation) || null;
    if(!activeConv) STATE.mobileThreadOpen = false;
    return { allMsgs, convs, activeConv };
  }

  function renderConvListHTML(convs){
    return convs.length ? convs.map(c => {
      const latest = c.msgs[0];
      const title = c.contact ? (c.contact + ' (' + maskStr(c.peer, 4, 4) + ')') : maskStr(c.peer, 4, 4);
      const line = c.line ? ('线路 ' + c.line.slice(0, 6)) : '历史线路';
      const preview = STATE.mask ? '••••••（隐私打码已开启）' : (latest ? latest.body : '');
      return '<div class="conv-item ' + (c.key === STATE.selectedConversation ? 'active' : '') + '" data-action="select-peer" data-peer="' + esc(c.key) + '">' +
        '<div class="conv-top"><span class="conv-peer">' + esc(title) + ' · ' + esc(line) + '</span><span class="conv-time">' + esc(fmtTime(latest && latest.timestamp)) + '</span></div>' +
        '<div style="display:flex;align-items:center;justify-content:space-between;gap:8px;margin-top:3px"><div class="conv-preview">' + esc(preview) + '</div>' + (c.unread ? '<span class="badge">' + c.unread + '</span>' : '') + '</div>' +
      '</div>';
    }).join('') : '<div class="empty">暂无符合条件的短信</div>';
  }

  function renderBubblesHTML(activeConv){
    const chronological = activeConv.msgs.slice().reverse();
    return chronological.map(m => {
      const isOut = m.direction === 'outgoing' || m.direction === 'outbound' || m.direction === 'sent';
      const bodyTxt = STATE.mask ? '••••••（点击右上角眼睛解除打码）' : (m.body || '');
      return '<div class="bubble-row ' + (isOut ? 'out' : 'in') + '">' +
        '<div class="bubble">' + esc(bodyTxt) + '</div>' +
        '<div class="bubble-foot">' +
          '<span>' + esc(fmtTime(m.timestamp)) + '</span>' +
          (m.recipient_display ? '<span>· ' + esc(maskTitle(m.recipient_display)) + '</span>' : '') +
          (m.status ? '<span>· ' + esc(m.status) + '</span>' : '') +
          '<button class="copy-btn" data-action="copy" data-val="' + esc(m.body || '') + '">复制</button>' +
        '</div>' +
      '</div>';
    }).join('');
  }

  function renderSMSRightHTML(activeConv, st){
    if(!activeConv){
      const emptyTxt = (STATE.smsSearch.trim() || STATE.smsFilter === 'unread')
        ? '暂无符合条件的会话'
        : '选择左侧会话查看完整短信内容';
      return '<div class="empty" style="margin:auto">' + emptyTxt + '</div>';
    }
    const ro = !st.allow_write;
    const sendPhoneDisplay = st.sms_line_label ? maskTitle(st.sms_line_label) : (st.phone_number ? maskStr(st.phone_number, 4, 4) : '线路 ' + (st.sms_line_id || '').slice(0,6));
    return '<div class="sms-right-head">' +
        '<div style="display:flex;align-items:center;gap:8px;min-width:0">' +
          '<button class="btn btn-xs sms-back" data-action="sms-back">← 返回</button>' +
          '<div style="min-width:0"><div style="font-weight:700;white-space:nowrap;overflow:hidden;text-overflow:ellipsis">' + esc(activeConv.contact || maskStr(activeConv.peer, 4, 4)) + '</div>' +
          (activeConv.contact ? '<div class="mono" style="font-size:11.5px;color:var(--muted)">' + esc(maskStr(activeConv.peer, 4, 4)) + '</div>' : '') + '</div>' +
        '</div>' +
        '<span class="pill" id="smsThreadCount">' + activeConv.msgs.length + ' 条</span>' +
      '</div>' +
      '<div class="msg-scroll" id="msgScroll">' + renderBubblesHTML(activeConv) + '</div>' +
      '<div class="sms-compose">' +
        '<div class="compose-row">' +
          '<textarea id="smsReplyInput" data-conversation="' + esc(activeConv.key) + '" class="textarea" style="min-height:42px;max-height:110px" placeholder="' + (st.vowifi_online ? '输入回复短信… (⌘/Ctrl+Enter 发送)' : 'VoWiFi 未注册，暂不可发送短信') + '"' + (ro || !st.vowifi_online ? ' disabled' : '') + '></textarea>' +
          '<button class="btn btn-primary" data-action="send-reply" data-to="' + esc(activeConv.peer) + '" data-line="' + esc(st.sms_line_id || '') + '" data-peer="' + esc(activeConv.key) + '"' + (ro || !st.vowifi_online ? ' disabled' : '') + '>发送</button>' +
        '</div>' +
        '<div class="compose-meta"><span id="smsSegHint">GSM-7 · 0 字 / 1 条</span><span>发送号码：' + esc(sendPhoneDisplay) + '</span></div>' +
      '</div>';
  }

  function updateHTML(el, html){
    if(el._renderedHTML === html) return;
    el.innerHTML = html;
    el._renderedHTML = html;
  }

  function updateSMSListsInPlace(){
    const prevPeer = STATE.selectedConversation;
    const { convs, activeConv } = buildSMSData();
    const listEl = document.querySelector('.conv-list');
    if(listEl) updateHTML(listEl, renderConvListHTML(convs));
    const shellEl = document.querySelector('.sms-shell');
    if(shellEl) shellEl.classList.toggle('thread-open', Boolean(STATE.mobileThreadOpen && activeConv));

    const rightEl = document.querySelector('.sms-right');
    const st = (STATE.snap && STATE.snap.status) || {};
    if(!activeConv){
      if(rightEl) rightEl.innerHTML = renderSMSRightHTML(null, st);
      return;
    }
    const msgEl = $('msgScroll');
    const sendBtn = rightEl ? rightEl.querySelector('[data-action="send-reply"]') : null;
    const btnPeer = sendBtn ? (sendBtn.getAttribute('data-peer') || '') : '';
    const peerChanged = activeConv.key !== prevPeer;
    if(peerChanged || !msgEl || btnPeer !== activeConv.key || !sendBtn || sendBtn.dataset.line !== (st.sms_line_id || '')){
      if(rightEl){
        rightEl.innerHTML = renderSMSRightHTML(activeConv, st);
        const newMsgEl = $('msgScroll');
        if(newMsgEl) newMsgEl.scrollTop = newMsgEl.scrollHeight;
        const newReply = $('smsReplyInput');
        if(newReply){
          const draft = STATE.smsDrafts[activeConv.key] || '';
          newReply.value = draft;
          updateSMSSegHint(draft);
        }
      }
      return;
    }
    const nearBottom = (msgEl.scrollHeight - msgEl.scrollTop - msgEl.clientHeight) <= 48;
    const prevTop = msgEl.scrollTop;
    updateHTML(msgEl, renderBubblesHTML(activeConv));
    syncSendControls();
    msgEl.scrollTop = nearBottom ? msgEl.scrollHeight : prevTop;
    const countEl = $('smsThreadCount');
    if(countEl) countEl.textContent = activeConv.msgs.length + ' 条';
  }

  function renderSMS(isBackgroundRefresh){
    const st = STATE.snap.status || {};
    const ro = !st.allow_write;
    const prevScrollEl = $('msgScroll');
    const prevConvEl = document.querySelector('.conv-list');
    const prevConvTop = prevConvEl ? prevConvEl.scrollTop : 0;
    const wasNearBottom = !prevScrollEl || ((prevScrollEl.scrollHeight - prevScrollEl.scrollTop - prevScrollEl.clientHeight) <= 48);
    const prevScrollTop = prevScrollEl ? prevScrollEl.scrollTop : 0;

    const { allMsgs, convs, activeConv } = buildSMSData();
    const convHtml = renderConvListHTML(convs);
    const rightHtml = renderSMSRightHTML(activeConv, st);

    $('mainContent').innerHTML =
      '<div class="page-head">' +
        '<div><h1 class="page-title">短信中心</h1><div class="page-sub">共 ' + allMsgs.length + ' 条记录 · ' + (st.unread_sms || 0) + ' 条未读</div></div>' +
        '<div class="head-actions">' +
          '<button class="btn btn-sm" data-action="sms-mark-read"' + (ro || !(st.unread_sms > 0) ? ' disabled' : '') + '>' + ICONS.check + '<span>全部已读</span></button>' +
          '<button class="btn btn-primary btn-sm" data-action="open-new-sms"' + (ro || !st.vowifi_online ? ' disabled' : '') + '>' + ICONS.plus + '<span>新短信</span></button>' +
        '</div>' +
      '</div>' +
      '<div class="sms-shell ' + (STATE.mobileThreadOpen && activeConv ? 'thread-open' : '') + '">' +
        '<div class="sms-left">' +
          '<div class="sms-left-top">' +
            '<input id="smsSearchInput" class="input" style="padding:8px 10px" placeholder="搜索号码或短信内容…" value="' + esc(STATE.smsSearch) + '">' +
            '<div class="seg-tabs" data-seg-id="sms">' +
              '<button class="seg-btn ' + (STATE.smsFilter === 'all' ? 'active' : '') + '" data-action="sms-filter" data-val="all">全部</button>' +
              '<button class="seg-btn ' + (STATE.smsFilter === 'unread' ? 'active' : '') + '" data-action="sms-filter" data-val="unread">未读 (' + (st.unread_sms || 0) + ')</button>' +
            '</div>' +
          '</div>' +
          '<div class="conv-list">' + convHtml + '</div>' +
        '</div>' +
        '<div class="sms-right">' + rightHtml + '</div>' +
      '</div>';

    if(activeConv && $('smsReplyInput')){
      const draft = STATE.smsDrafts[activeConv.key] || '';
      $('smsReplyInput').value = draft;
      updateSMSSegHint(draft);
    }
    const scroll = $('msgScroll');
    if(scroll){
      scroll.scrollTop = (!isBackgroundRefresh || wasNearBottom) ? scroll.scrollHeight : prevScrollTop;
    }
    const convListEl = document.querySelector('.conv-list');
    if(convListEl && isBackgroundRefresh){
      convListEl.scrollTop = prevConvTop;
    }
  }

  function segmentInfo(text){
    const basic = "@£$¥èéùìòÇ\nØø\rÅåΔ_ΦΓΛΩΠΨΣΘΞÆæßÉ !\"#¤%&'()*+,-./0123456789:;<=>?¡ABCDEFGHIJKLMNOPQRSTUVWXYZÄÖÑÜ§¿abcdefghijklmnopqrstuvwxyzäöñüà";
    const extended = "\f^{}\\[~]|€";
    const chars = Array.from(text);
    const gsm = chars.every(ch => basic.includes(ch) || extended.includes(ch));
    const units = chars.map(ch => gsm ? (extended.includes(ch) ? 2 : 1) : ch.length);
    const len = units.reduce((a, b) => a + b, 0);
    const max = gsm ? (len <= 160 ? 160 : 153) : (len <= 70 ? 70 : 67);
    let segments = len ? 1 : 0, used = 0;
    for(const n of units){
      if(used + n > max){ segments++; used = 0; }
      used += n;
    }
    return {segments, hint:(gsm ? 'GSM-7' : 'UCS-2') + ' · ' + segments + '/8 段' + (segments > 8 ? '，请缩短正文' : '')};
  }

  function validNumber(raw, voice=false){
    const n = raw.trim().replace(/[ ()-]/g,'');
    if(voice && /[*#]/.test(n)) return /^[0-9*#]{1,40}$/.test(n) && /[0-9]/.test(n);
    return (!n.startsWith('+') || raw.trim().startsWith('+')) && /^(?:\+[1-9][0-9]{0,14}|[0-9]{1,20})$/.test(n);
  }

  function syncSendControls(){
    if(!STATE.snap) return;
    const st = STATE.snap.status || {};
    const ready = st.allow_write && st.vowifi_online && !STATE.syncFails;
    const action = name => document.querySelector('[data-action="'+name+'"]');
    const reply = $('smsReplyInput'), send = action('send-reply');
    const compose = $('newSmsBody'), submit = action('submit-new-sms');
    function syncSMS(input, btn, to, key, hint){
      const {segments, hint:summary} = segmentInfo(input.value);
      const error = !st.allow_write ? '只读模式' : !ready || !st.sms_line_id ? '发信线路未连接' :
        !validNumber(to) ? '收件号码无效' : !input.value.trim() ? '请输入正文' : '';
      input.disabled = !ready || !st.sms_line_id;
      const busy = STATE.smsPending.has(key);
      btn.disabled = busy || !!error || segments > 8 || btn.classList.contains('is-loading');
      if(hint) hint.textContent = (busy ? '等待 SMSC 确认 · ' : error ? error + ' · ' : '') + summary;
    }
    if(reply && send) syncSMS(reply, send, send.dataset.to || '', reply.dataset.conversation, $('smsSegHint'));
    if(compose && submit) syncSMS(compose, submit, $('newSmsTo').value, 'new', $('newSmsHint'));
    if(action('open-new-sms')) action('open-new-sms').disabled = !ready || !st.sms_line_id;
    const dial = $('dialNumberInput'), call = action('call-dial');
    if(dial && call){
      dial.disabled = !ready;
      call.disabled = !ready || !validNumber(dial.value,true) || call.classList.contains('is-loading');
      if($('dialHint')) $('dialHint').textContent = !ready ? '网关只读或线路未连接' : dial.value && !validNumber(dial.value,true) ? '号码格式无效，支持国际号码和 *、# 短码' : '';
    }
    for(const button of document.querySelectorAll('[data-action="redial"]')){
      button.disabled = !ready || !validNumber(button.dataset.num || '', true) || button.classList.contains('is-loading');
    }
  }

  function updateSMSSegHint(text){
    syncSendControls();
    if($('smsSegHint') && $('smsReplyInput')?.value !== text) $('smsSegHint').textContent = segmentInfo(text).hint;
  }

  function newRequestID(){
    if(crypto.randomUUID) return crypto.randomUUID();
    const b = crypto.getRandomValues(new Uint8Array(16));
    b[6] = (b[6] & 15) | 64;
    b[8] = (b[8] & 63) | 128;
    return Array.from(b, (v,i) => ([4,6,8,10].includes(i) ? '-' : '') + v.toString(16).padStart(2,'0')).join('');
  }

  async function postSMS(key, to, text, line, btn){
    const previous = STATE.smsRetry.get(key);
    const id = previous && previous.to === to && previous.text === text && previous.line === line ? previous.id : newRequestID();
    STATE.smsPending.set(key,id);
    STATE.smsRetry.set(key,{id,to,text,line});
    setBtnLoading(btn);
    syncSendControls();
    try {
      const result = await api('POST', '/api/sms/send', {to, text, expected_line_id:line, request_id:id});
      if(STATE.smsRetry.get(key)?.id === id) STATE.smsRetry.delete(key);
      return result;
    } catch(err){
      if(err.status && err.status !== 409 && STATE.smsRetry.get(key)?.id === id) STATE.smsRetry.delete(key);
      throw err;
    } finally {
      if(STATE.smsPending.get(key) === id) STATE.smsPending.delete(key);
    }
  }

  // ==================== TAB 4: CALLS & RECORDINGS ====================
  function renderCalls(){
    const st = STATE.snap.status || {};
    const calls = STATE.snap.calls || [];
    const recs = STATE.snap.recordings || [];
    const live = st.active_call || {};
    const ro = !st.allow_write;

    const dialSection = live.is_active
      ? '<div class="call-live"><div><div style="font-weight:700;font-size:15px">正在通话：' + esc(live.remote_number ? maskStr(live.remote_number, 4, 4) : '未知号码') + '</div><div style="font-size:12.5px;color:var(--green-text)">' + esc(live.label || '通话中') + '</div></div><button class="btn btn-danger btn-sm" data-action="call-hangup"' + (ro ? ' disabled' : '') + '>挂断</button></div>'
      : '<section class="card"><div id="dialHint" class="hint"></div><div class="dial-bar"><input id="dialNumberInput" class="input mono" style="flex:1;min-width:180px" placeholder="输入目标号码（支持 + 国际区号）…"' + (ro || !st.vowifi_online ? ' disabled' : '') + '><button class="btn btn-primary" data-action="call-dial"' + (ro || !st.vowifi_online ? ' disabled' : '') + '>' + ICONS.phone + '<span>VoWiFi 拨号</span></button></div><div class="hint">' + (st.vowifi_online ? '通过当前 iPad 端 VoWiFi 隧道外呼（音频在 iPad 侧输出）。' : '请先在「设备」页启动 VoWiFi 注册后再拨号。') + '</div></section>';

    let listHtml = '';
    if(STATE.callsSubTab === 'history'){
      listHtml = calls.length ? '<div class="profile-list">' + calls.map(c => {
        const icon = c.direction === 'incoming' ? '呼入' : (c.direction === 'missed' ? '未接' : '呼出');
        const pillCls = c.direction === 'missed' ? 'red' : '';
        return '<div class="prof-row">' +
          '<div class="prof-info">' +
            '<div class="prof-top"><span class="prof-name">' + esc(c.contact_name || maskStr(c.number, 4, 4)) + '</span><span class="pill ' + pillCls + '">' + icon + '</span></div>' +
            '<div class="prof-meta"><span class="mono">' + esc(maskStr(c.number, 4, 4)) + '</span><span>' + esc(fmtTime(c.timestamp)) + '</span><span>时长 ' + esc(fmtDur(c.duration_seconds)) + '</span>' + (c.local_line ? '<span>线路：' + esc(maskTitle(c.local_line)) + '</span>' : '') + '</div>' +
          '</div>' +
          '<div class="prof-acts"><button class="btn btn-xs" data-action="redial" data-num="' + esc(c.number) + '"' + (ro || !st.vowifi_online ? ' disabled' : '') + '>' + ICONS.phone + '<span>回拨</span></button></div>' +
        '</div>';
      }).join('') + '</div>' : '<div class="card empty">暂无通话记录</div>';
    } else {
      listHtml = recs.length ? '<div class="stack">' + recs.map(r => {
        const isPlaying = STATE.playingRecId === r.id && STATE.activeAudioURL;
        const trTxt = STATE.mask ? '••••••（隐私打码已开启）' : r.transcript;
        const tlTxt = STATE.mask ? '••••••（隐私打码已开启）' : r.translation;
        return '<div class="rec-card">' +
          '<div style="display:flex;align-items:center;justify-content:space-between;gap:10px;flex-wrap:wrap">' +
            '<div><div style="font-weight:600">' + esc(r.contact_name || maskStr(r.phone_number, 4, 4)) + ' <span class="pill">' + esc(r.formatted_duration) + '</span></div><div class="hint">' + esc(fmtTime(r.created_at)) + ' · ' + esc(r.file_name) + '</div></div>' +
            '<div style="display:flex;gap:6px">' +
              '<button class="btn btn-xs btn-primary" data-action="rec-play" data-id="' + esc(r.id) + '">' + ICONS.play + '<span>' + (isPlaying ? '重载播放' : '在线播放') + '</span></button>' +
              '<button class="btn btn-xs" data-action="rec-download" data-id="' + esc(r.id) + '" data-name="' + esc(r.file_name) + '">' + ICONS.download + '<span>下载 WAV</span></button>' +
            '</div>' +
          '</div>' +
          (isPlaying ? '<audio id="activeRecAudio" class="rec-audio" controls playsinline src="' + esc(STATE.activeAudioURL) + '"></audio>' : '') +
          (r.transcript ? '<div class="rec-text"><strong>转写：</strong>' + esc(trTxt) + '</div>' : '') +
          (r.translation ? '<div class="rec-text"><strong>翻译：</strong>' + esc(tlTxt) + '</div>' : '') +
        '</div>';
      }).join('') + '</div>' : '<div class="card empty">暂无本地通话录音（在 iPad 通话界面点击录音后会自动同步到此处）。</div>';
    }

    $('mainContent').innerHTML =
      '<div class="page-head">' +
        '<div><h1 class="page-title">通话与本地录音</h1><div class="page-sub">' + calls.length + ' 条通话记录 · ' + recs.length + ' 份本地 WAV 录音</div></div>' +
        '<div class="seg-tabs" data-seg-id="calls" style="width:220px">' +
          '<button class="seg-btn ' + (STATE.callsSubTab === 'history' ? 'active' : '') + '" data-action="calls-subtab" data-val="history">通话记录 (' + calls.length + ')</button>' +
          '<button class="seg-btn ' + (STATE.callsSubTab === 'recordings' ? 'active' : '') + '" data-action="calls-subtab" data-val="recordings">本地录音 (' + recs.length + ')</button>' +
        '</div>' +
      '</div>' +
      '<div class="stack">' + dialSection + listHtml + '</div>';
  }

  // ==================== TAB 5: PER-CARD CONFIG & POLICY ====================
  function renderConfig(){
    const st = STATE.snap.status || {};
    const cfg = STATE.snap.config || {};
    const ro = !st.allow_write;
    const policyKey = cfg.policy_key || '';
    STATE.editingPolicyKey = policyKey;
    const s5Res = (STATE.s5TestResult && STATE.s5TestResult.policyKey === policyKey) ? STATE.s5TestResult : null;
    const models = (cfg.device_models || []).map(m =>
      '<option value="' + esc(m.id) + '"' + (m.id === cfg.device_model_preset ? ' selected' : '') + '>' + esc(m.name) + '</option>'
    ).join('');

    $('mainContent').innerHTML =
      (ro ? '<div class="ro-banner">' + ICONS.lock + '<span>当前为仅只读模式，请在 iPad 端开启「允许写操作」后再修改卡片策略。</span></div>' : '') +
      '<div class="page-head">' +
        '<div><h1 class="page-title">按卡 VoWiFi 策略</h1><div class="page-sub">当前作用域：<strong>' + esc(maskTitle(cfg.policy_label || '全局默认')) + '</strong>（切卡时自动记忆与恢复）</div></div>' +
        '<button class="btn btn-primary btn-sm" data-action="save-config"' + (ro ? ' disabled' : '') + '>' + ICONS.check + '<span>保存策略</span></button>' +
      '</div>' +
      '<form id="cfgForm" class="stack">' +
        '<div class="grid-2">' +
          '<section class="card">' +
            '<div class="card-head"><h2 class="card-title">终端机型与 IMEI 伪装</h2></div>' +
            '<div class="field"><label for="cfgPreset">终端机型预设 (TAC)</label><select id="cfgPreset" class="select">' + models + '</select><div class="hint">按当前卡确定性生成通过 Luhn 校验的 15 位 IMEI。</div></div>' +
            '<div class="field"><label for="cfgImei">自定义 15 位 IMEI（仅自定义模式生效）</label><input id="cfgImei" class="input mono" value="' + esc(cfg.custom_imei || '') + '" placeholder="留空按预设自动生成"><div class="hint">当前生效 IMEI：<span class="mono">' + esc(cfg.effective_imei_masked || '自动') + '</span></div></div>' +
            '<div class="check-row"><label for="cfgDoh">启用 DoH 绕过代理 Fake-IP 解析 ePDG</label><label class="switch"><input id="cfgDoh" type="checkbox"' + (cfg.use_doh_bypass ? ' checked' : '') + '><span class="slider"></span></label></div>' +
            '<div class="check-row"><label for="cfgAutoRec">断线自动重连</label><label class="switch"><input id="cfgAutoRec" type="checkbox"' + (cfg.auto_reconnect_enabled ? ' checked' : '') + '><span class="slider"></span></label></div>' +
            '<div class="grid-2" style="gap:10px">' +
              '<div class="field"><label for="cfgKa">NAT-T 保活 (10–60秒)</label><input id="cfgKa" class="input mono" type="number" min="10" max="60" value="' + esc(cfg.keepalive_seconds || 20) + '"></div>' +
              '<div class="field"><label for="cfgRecMax">最大自动重连 (1–5次)</label><input id="cfgRecMax" class="input mono" type="number" min="1" max="5" value="' + esc(cfg.auto_reconnect_max || 3) + '"></div>' +
            '</div>' +
          '</section>' +

          '<section class="card">' +
            '<div class="card-head"><h2 class="card-title">IMS / ePDG 参数覆盖</h2></div>' +
            '<div class="field"><label for="cfgEpdg">自定义 ePDG 主机 / IP</label><input id="cfgEpdg" class="input mono" value="' + esc(cfg.custom_epdg || '') + '" placeholder="默认：' + esc(cfg.default_epdg || '自动推导') + '"></div>' +
            '<div class="field"><label for="cfgIms">自定义 IMS 域名</label><input id="cfgIms" class="input mono" value="' + esc(cfg.custom_ims_domain || '') + '" placeholder="默认：' + esc(cfg.default_ims_domain || '自动推导') + '"></div>' +
            '<div class="field"><label for="cfgPcscf">自定义 P-CSCF 地址</label><input id="cfgPcscf" class="input mono" value="' + esc(cfg.custom_pcscf || '') + '" placeholder="留空使用 ePDG 下发地址"></div>' +
            '<div class="grid-2" style="gap:10px">' +
              '<div class="field"><label for="cfgApn">APN</label><input id="cfgApn" class="input mono" value="' + esc(cfg.custom_apn || 'ims') + '"></div>' +
              '<div class="field"><label for="cfgSmsc">SMSC 短信中心</label><input id="cfgSmsc" class="input mono" value="' + esc(cfg.custom_smsc || '') + '" placeholder="留空自动"></div>' +
            '</div>' +
          '</section>' +
        '</div>' +

        '<section class="card">' +
          '<div class="card-head"><h2 class="card-title">按卡 SOCKS5 UDP 前置代理 (RFC 1928)</h2><button type="button" class="btn btn-xs" data-action="test-socks5"' + (ro ? ' disabled' : '') + '>测试 UDP 连通性</button></div>' +
          '<div class="check-row"><label for="cfgS5En">为此卡的 IKEv2 / ESP 流量启用 SOCKS5 UDP 代理</label><label class="switch"><input id="cfgS5En" type="checkbox"' + (cfg.socks5_enabled ? ' checked' : '') + '><span class="slider"></span></label></div>' +
          '<div class="grid-2" style="gap:10px">' +
            '<div class="field"><label for="cfgS5Host">代理服务器 IP / 域名</label><input id="cfgS5Host" class="input mono" value="' + esc(cfg.socks5_host || '') + '" placeholder="例如 192.168.1.2 或 100.x.y.z"></div>' +
            '<div class="field"><label for="cfgS5Port">端口</label><input id="cfgS5Port" class="input mono" type="number" min="1" max="65535" value="' + esc(cfg.socks5_port || 1080) + '"></div>' +
            '<div class="field"><label for="cfgS5User">用户名（可选）</label><input id="cfgS5User" class="input mono" value="' + esc(cfg.socks5_username || '') + '" placeholder="无认证可留空"></div>' +
            '<div class="field"><label for="cfgS5Pass">密码（存于 iPad Keychain）</label><input id="cfgS5Pass" class="input mono" type="password" value="" placeholder="' + (cfg.has_socks5_password ? '已安全保存（留空保持不变）' : '无认证可留空') + '"></div>' +
          '</div>' +
          (cfg.has_socks5_password ? '<div class="check-row"><label for="cfgS5ClearPwd">保存时清除已保存的 SOCKS5 密码</label><label class="switch"><input id="cfgS5ClearPwd" type="checkbox"><span class="slider"></span></label></div>' : '') +
          '<div id="s5TestOut" class="hint' + (s5Res ? '' : ' hidden') + '" style="' + (s5Res ? ('color:' + (s5Res.ok ? 'var(--green-text)' : 'var(--red)') + ';font-weight:600') : '') + '">' + (s5Res ? esc(s5Res.text) : '') + '</div>' +
          '<div class="hint">需要上游代理开启 UDP Associate（如 Clash / sing-box / Xray / 软路由）。修改后重新连接 VoWiFi 生效。</div>' +
        '</section>' +
      '</form>';
  }

  // ==================== TAB 6: AUTOMATION & LOGS ====================
  function getFilteredLogText(){
    const logs = (STATE.snap && STATE.snap.logs) || {};
    const rawLines = STATE.logSource === 'reader' ? (logs.reader || []) : (logs.vowifi || []);
    const fk = STATE.logFilter.trim().toLowerCase();
    const shownLines = fk ? rawLines.filter(l => String(l).toLowerCase().includes(fk)) : rawLines;
    return shownLines.length ? shownLines.join('\n') : '暂无匹配日志';
  }

  function updateLogsInPlace(){
    const term = $('logTerm');
    if(!term) return;
    const nearBottom = (term.scrollHeight - term.scrollTop - term.clientHeight) <= 48;
    const prevTop = term.scrollTop;
    term.textContent = getFilteredLogText();
    term.scrollTop = nearBottom ? term.scrollHeight : prevTop;
  }

  function renderAutomation(isBackgroundRefresh){
    const st = STATE.snap.status || {};
    const auto = STATE.snap.automation || {};
    const logs = STATE.snap.logs || {};
    const ro = !st.allow_write;
    const prevTerm = $('logTerm');
    const wasNearBottom = !prevTerm || ((prevTerm.scrollHeight - prevTerm.scrollTop - prevTerm.clientHeight) <= 48);
    const prevTop = prevTerm ? prevTerm.scrollTop : 0;

    $('mainContent').innerHTML =
      '<div class="page-head"><div><h1 class="page-title">自动化与实时日志</h1><div class="page-sub">多卡巡检、消息转发、证书自动续签与底层协议日志</div></div></div>' +
      '<div class="stack">' +
        '<div class="grid-4">' +
          '<div class="card">' +
            '<div class="card-head" style="margin-bottom:8px"><h3 class="card-title">多卡巡检</h3><span class="pill ' + (auto.patrolling ? 'green' : '') + '">' + (auto.patrolling ? ('进行中 ' + esc(auto.patrol_progress)) : '空闲') + '</span></div>' +
            '<div class="hint" style="min-height:32px">' + esc(auto.patrol_step || '按序切卡并拉起 VoWiFi 收取积压短信') + '</div>' +
            '<div style="margin-top:10px">' + (auto.patrolling
              ? '<button class="btn btn-danger-soft btn-sm btn-block" data-action="patrol-stop"' + (ro ? ' disabled' : '') + '>停止巡检</button>'
              : '<button class="btn btn-sm btn-block" data-action="patrol-start"' + (ro ? ' disabled' : '') + '>立即巡检一轮</button>') + '</div>' +
          '</div>' +
          '<div class="card">' +
            '<div class="card-head" style="margin-bottom:8px"><h3 class="card-title">短信转发</h3><span class="pill ' + (auto.forward_enabled ? 'green' : '') + '">' + (auto.forward_enabled ? '已启用' : '已关闭') + '</span></div>' +
            '<div class="kpi-val">' + (auto.active_channels || 0) + ' 个通道</div><div class="hint">Telegram / Bark / Webhook / 企微</div>' +
          '</div>' +
          '<div class="card">' +
            '<div class="card-head" style="margin-bottom:8px"><h3 class="card-title">Telegram Bot</h3><span class="pill ' + (auto.tg_polling ? 'green' : '') + '">' + (auto.tg_polling ? '轮询中' : '未启用') + '</span></div>' +
            '<div class="hint">' + esc(auto.tg_status || '未启动远程控制') + '</div>' +
          '</div>' +
          '<div class="card">' +
            '<div class="card-head" style="margin-bottom:8px"><h3 class="card-title">' + (auto.acme_is_staging ? 'HTTPS 证书' : '绿锁证书') + '</h3>' + (auto.acme_is_staging ? '<span class="pill amber">Staging 测试</span>' : '<span class="pill ' + (auto.acme_auto_renew ? 'green' : '') + '">' + (auto.acme_auto_renew ? '自动续签' : '手动') + '</span>') + '</div>' +
            '<div class="hint mono">' + esc(auto.acme_domain || '未绑定域名') + '</div>' +
            '<div class="hint"' + (auto.acme_is_staging ? ' style="color:var(--amber)"' : '') + '>' + (auto.acme_is_staging ? '⚠️ Staging 测试证书（非绿锁），请关闭 Staging 后签发正式证书' : (auto.acme_expires_at ? ('到期：' + esc(auto.acme_expires_at.slice(0,10))) : esc(auto.acme_summary || '请在 iPad 网关 TLS 页配置'))) + '</div>' +
          '</div>' +
        '</div>' +

        '<section class="card">' +
          '<div class="card-head">' +
            '<div style="display:flex;align-items:center;gap:10px;flex-wrap:wrap">' +
              '<h2 class="card-title">实时协议日志</h2>' +
              '<div class="seg-tabs" data-seg-id="logs" style="width:210px">' +
                '<button class="seg-btn ' + (STATE.logSource === 'vowifi' ? 'active' : '') + '" data-action="log-src" data-val="vowifi">VoWiFi (' + (logs.vowifi || []).length + ')</button>' +
                '<button class="seg-btn ' + (STATE.logSource === 'reader' ? 'active' : '') + '" data-action="log-src" data-val="reader">APDU (' + (logs.reader || []).length + ')</button>' +
              '</div>' +
            '</div>' +
            '<div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">' +
              '<input id="logFilterInput" class="input" style="width:180px;padding:6px 10px" placeholder="关键词过滤…" value="' + esc(STATE.logFilter) + '">' +
              '<button class="btn btn-xs" data-action="copy-logs">' + ICONS.copy + '<span>复制日志</span></button>' +
            '</div>' +
          '</div>' +
          '<div class="terminal" id="logTerm">' + esc(getFilteredLogText()) + '</div>' +
        '</section>' +
      '</div>';

    const term = $('logTerm');
    if(term){
      term.scrollTop = (!isBackgroundRefresh || wasNearBottom) ? term.scrollHeight : prevTop;
    }
  }

  // ==================== MODALS ====================
  function openModal(html, name){
    clearTimeout(STATE.modalCloseTimer);
    STATE.backdropPressInsideModal = false;
    const backdrop = $('modalBackdrop');
    const body = $('modalBody');
    const wasOpen = !backdrop.classList.contains('hidden') && STATE.activeModal === (name || 'modal');
    let prevScroll = 0;
    if(wasOpen){
      const scroller = body.querySelector('[data-modal-scroll]');
      if(scroller) prevScroll = scroller.scrollTop;
    }
    STATE.activeModal = name || 'modal';
    body.innerHTML = html;
    if(wasOpen){
      const scroller = body.querySelector('[data-modal-scroll]');
      if(scroller) scroller.scrollTop = prevScroll;
      backdrop.classList.add('open');
      return;
    }
    backdrop.classList.remove('hidden');
    requestAnimationFrame(() => backdrop.classList.add('open'));
  }
  function closeModal(immediate){
    clearTimeout(STATE.modalCloseTimer);
    STATE.activeModal = '';
    STATE.notifConfirmClearAll = false;
    STATE.backdropPressInsideModal = false;
    const backdrop = $('modalBackdrop');
    backdrop.classList.remove('open');
    const finish = () => {
      if(!STATE.activeModal){
        backdrop.classList.add('hidden');
        $('modalBody').innerHTML = '';
      }
    };
    if(immediate || prefersReducedMotion()){ finish(); return; }
    STATE.modalCloseTimer = setTimeout(finish, 230);
  }

  function openDownloadModal(){
    const status = (STATE.snap && STATE.snap.status) || {};
    const slot = status.slot_name;
    const eid = status.eid;
    if(!slot || !eid){ toast('请先读取目标 eUICC 和 EID'); return; }
    openModal(
      '<div class="modal-head"><h3 class="modal-title">远程写入 eSIM (LPA)</h3><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div>' +
      '<div class="field"><label for="lpaInput">LPA 激活码</label><textarea id="lpaInput" class="textarea mono" placeholder="LPA:1$smdp.example.com$MATCHING-ID"></textarea></div>' +
      '<div class="field"><label for="lpaCC">确认码 Confirmation Code（可选）</label><input id="lpaCC" class="input mono" placeholder="无确认码请留空"></div>' +
      '<div id="downloadTarget" data-slot="' + esc(slot) + '" data-eid="' + esc(eid) + '" class="hint">写入目标：' + esc(slot) + ' · EID …' + esc(eid.slice(-8)) + '</div>' +
      '<div class="modal-foot"><button class="btn" data-action="close-modal">取消</button><button class="btn btn-primary" data-action="submit-download">开始写卡</button></div>',
      'download'
    );
  }

  function openRenameModal(iccid, title){
    openModal(
      '<div class="modal-head"><h3 class="modal-title">重命名 eSIM Profile</h3><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div>' +
      '<div class="field"><label for="renameInput">新名称</label><input id="renameInput" class="input" value="' + esc(title) + '" maxlength="40"><div class="hint mono">ICCID：' + esc(maskStr(iccid, 6, 4)) + '</div></div>' +
      '<div class="modal-foot"><button class="btn" data-action="close-modal">取消</button><button class="btn btn-primary" data-action="submit-rename" data-iccid="' + esc(iccid) + '">保存名称</button></div>',
      'rename'
    );
  }

  function openDeleteModal(iccid, title){
    openModal(
      '<div class="modal-head"><h3 class="modal-title" style="color:var(--red)">永久删除 eSIM Profile</h3><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div>' +
      '<p style="margin:0 0 10px">确认要从 eUICC 芯片中永久删除 <strong>' + esc(maskTitle(title)) + '</strong> 吗？</p>' +
      '<div class="hint mono" style="margin-bottom:12px">ICCID：' + esc(maskStr(iccid, 6, 4)) + '</div>' +
      '<div class="ro-banner" style="border-left-color:var(--red);color:var(--red)">删除后不可恢复，请确认该号码无需再使用或支持重新下发二维码。</div>' +
      '<div class="modal-foot"><button class="btn" data-action="close-modal">取消</button><button class="btn btn-danger" data-action="submit-delete" data-iccid="' + esc(iccid) + '">确认删除</button></div>',
      'delete'
    );
  }

  function openNotificationsModal(){
    const list = (STATE.snap && STATE.snap.notifications) || [];
    const st = (STATE.snap && STATE.snap.status) || {};
    const ro = !st.allow_write;
    const busy = Boolean(STATE.notifBusyText);
    const totalCount = Math.max(list.length, st.total_notifications || 0);
    const pendingCount = list.filter(n => n.status === '待发').length;
    const sentCount = list.filter(n => n.status === '已发').length;

    const isImp = (n) => Boolean(n.is_important || n.group === 'important' || n.operation === '安装' || n.operation === '删除');
    const importantList = list.filter(isImp);
    const toggleList = list.filter(n => !isImp(n));
    const importantSendable = importantList.filter(n => n.is_current_chip && n.is_on_card && n.status !== '已发');

    const roBanner = ro
      ? '<div class="ro-banner" style="margin-bottom:10px">当前网关为只读模式，无法上报或删除通知。请先在 iPad 端「局域网安全网关」中开启「允许远程写入操作」。</div>'
      : '';

    const busyBanner = busy
      ? '<div class="ro-banner" style="margin-bottom:10px;border-left-color:var(--accent);color:var(--text)">' + esc(STATE.notifBusyText) + '</div>'
      : '';

    const importantWarn = importantSendable.length > 0
      ? '<div class="hint" style="color:var(--red);font-weight:600;margin:0">注意：其中含 ' + importantSendable.length + ' 条未上报的「安装/删除」通知，建议先点「一键上报并删」，避免影响原二维码重下或套餐激活。</div>'
      : '<div class="hint" style="margin:0">将同步向当前 eUICC 芯片下发删除指令（释放芯片空间）并清除本机历史记录，删除后不可恢复。</div>';

    const confirmBanner = STATE.notifConfirmClearAll
      ? '<div class="ro-banner" style="margin-bottom:10px;border-left-color:var(--red);color:var(--text);display:flex;flex-direction:column;align-items:stretch;gap:8px">' +
          '<div style="font-weight:600;color:var(--red)">确认清空全部 ' + totalCount + ' 条通知？</div>' +
          importantWarn +
          '<div style="display:flex;gap:8px;flex-wrap:wrap">' +
            (importantSendable.length > 0 ? '<button class="btn btn-xs btn-primary" data-action="notif-send-important"' + (ro || busy ? ' disabled' : '') + '>先上报安装/删除 (' + importantSendable.length + ')</button>' : '') +
            '<button class="btn btn-xs btn-danger" data-action="notif-clear-all-confirm"' + (busy ? ' disabled' : '') + '>仍要清空全部</button>' +
            '<button class="btn btn-xs" data-action="notif-clear-all-cancel"' + (busy ? ' disabled' : '') + '>取消</button>' +
          '</div>' +
        '</div>'
      : '';

    const toolbar = list.length ? (
      '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap;margin-bottom:10px">' +
        '<div style="display:flex;gap:6px;flex-wrap:wrap">' +
          '<button class="btn btn-xs' + (STATE.notifFilter === 'all' ? ' btn-primary' : '') + '" data-action="notif-filter" data-val="all">全部分组 (' + list.length + ')</button>' +
          '<button class="btn btn-xs' + (STATE.notifFilter === 'important' ? ' btn-primary' : '') + '" data-action="notif-filter" data-val="important">安装/删除 (' + importantList.length + ')</button>' +
          '<button class="btn btn-xs' + (STATE.notifFilter === 'toggle' ? ' btn-primary' : '') + '" data-action="notif-filter" data-val="toggle">启用/停用 (' + toggleList.length + ')</button>' +
        '</div>' +
        '<div style="display:flex;gap:6px;flex-wrap:wrap">' +
          (sentCount > 0 ? '<button class="btn btn-xs" data-action="notif-clear-sent"' + (ro || busy ? ' disabled' : '') + '>清理已发 (' + sentCount + ')</button>' : '') +
          '<button class="btn btn-xs btn-danger-soft" data-action="notif-clear-all-ask"' + (ro || busy ? ' disabled' : '') + '>清空全部</button>' +
        '</div>' +
      '</div>'
    ) : '';

    const renderNotifCard = (n) => {
      const canSend = !ro && !busy && n.is_current_chip && n.is_on_card && n.status !== '已发';
      const flag = n.flag ? (esc(n.flag) + ' ') : '';
      const rawLabel = n.display_label || n.phone_number || n.profile_title || '';
      const titleHtml = rawLabel
        ? '<strong>' + flag + esc(maskTitle(rawLabel)) + '</strong>'
        : '<strong style="color:var(--muted)">' + flag + '已删卡 / 未备注' + (n.iccid ? (' · 尾号 ' + esc(String(n.iccid).slice(-4))) : '') + '</strong>';
      const opCls = n.operation === '删除' ? 'red' : (n.operation === '安装' ? 'amber' : '');
      const statusCls = n.status === '已发' ? 'green' : (n.status === '失败' || n.status === '无法取出' ? 'red' : 'blue');
      const metaParts = [];
      if(n.carrier) metaParts.push(esc(n.carrier));
      if(n.iccid) metaParts.push('ICCID ' + esc(maskStr(n.iccid, 4, 4)));
      if(n.address) metaParts.push(esc(n.address));
      if(n.timestamp) metaParts.push(esc(fmtTime(n.timestamp)));

      return '<div class="rec-card" style="margin-bottom:8px">' +
        '<div style="display:flex;justify-content:space-between;gap:8px;align-items:flex-start;flex-wrap:wrap">' +
          '<div style="min-width:0">' +
            '<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">' +
              titleHtml +
              '<span class="pill ' + opCls + '">#' + esc(n.seq_number) + ' ' + esc(n.operation) + '</span>' +
              '<span class="pill ' + statusCls + '">' + esc(n.status) + '</span>' +
              (!n.is_current_chip ? '<span class="pill">其他芯片</span>' : '') +
              (!n.profile_present && rawLabel ? '<span class="pill">历史卡</span>' : '') +
            '</div>' +
          '</div>' +
          '<div style="display:flex;gap:6px;flex-wrap:wrap;flex-shrink:0">' +
            (canSend ? '<button class="btn btn-xs btn-primary" data-action="notif-send-remove" data-id="' + esc(n.id) + '">上报并删</button>' : '') +
            (canSend ? '<button class="btn btn-xs" data-action="notif-send" data-id="' + esc(n.id) + '">仅上报</button>' : '') +
            '<button class="btn btn-xs btn-danger-soft" data-action="notif-remove" data-id="' + esc(n.id) + '"' + (ro || busy ? ' disabled' : '') + '>删除</button>' +
          '</div>' +
        '</div>' +
        '<div class="hint mono" style="margin-top:4px;word-break:break-all">' + metaParts.join(' · ') + '</div>' +
        (n.last_error
          ? '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;margin-top:4px;flex-wrap:wrap">' +
              '<div class="hint" style="color:var(--red);margin:0">' + esc(n.last_error) + '</div>' +
              (!ro && !busy ? '<button class="btn btn-xs" data-action="notif-remove-local" data-id="' + esc(n.id) + '">仅删本机记录</button>' : '') +
            '</div>'
          : '') +
      '</div>';
    };

    const renderGroupSection = (title, desc, badgeCls, actionHtml, items) => {
      if(!items.length) return '';
      return '<div style="margin-bottom:14px">' +
        '<div style="display:flex;justify-content:space-between;align-items:center;gap:8px;flex-wrap:wrap;padding:6px 2px 8px">' +
          '<div>' +
            '<div style="display:flex;align-items:center;gap:6px;flex-wrap:wrap">' +
              '<span style="font-size:13px;font-weight:600">' + esc(title) + '</span>' +
              '<span class="pill ' + badgeCls + '">' + items.length + ' 条</span>' +
            '</div>' +
            '<div class="hint" style="margin-top:2px">' + esc(desc) + '</div>' +
          '</div>' +
          '<div style="display:flex;gap:6px;flex-wrap:wrap">' + actionHtml + '</div>' +
        '</div>' +
        items.map(renderNotifCard).join('') +
      '</div>';
    };

    let body = '';
    if(!list.length){
      body = '<div class="empty">暂无 eUICC 通知记录</div>';
    } else {
      const showImp = STATE.notifFilter === 'all' || STATE.notifFilter === 'important';
      const showTog = STATE.notifFilter === 'all' || STATE.notifFilter === 'toggle';
      const impAction = importantSendable.length > 0
        ? '<button class="btn btn-xs btn-primary" data-action="notif-send-important"' + (ro || busy ? ' disabled' : '') + '>一键上报并删 (' + importantSendable.length + ')</button>'
        : '';
      const togAction = toggleList.length > 0
        ? '<button class="btn btn-xs btn-danger-soft" data-action="notif-clear-toggle"' + (ro || busy ? ' disabled' : '') + '>一键清理启停 (' + toggleList.length + ')</button>'
        : '';

      if(showImp){
        body += renderGroupSection(
          '安装 / 删除通知（重要）',
          '涉及原二维码重下或套餐激活状态，建议先上报并删，避免误清',
          'amber',
          impAction,
          importantList
        );
      }
      if(showTog){
        body += renderGroupSection(
          '启用 / 停用通知（日常切卡）',
          '日常切卡回执，可直接安全一键清理，不影响任何卡片与号码',
          '',
          togAction,
          toggleList
        );
      }
      if(!body){
        body = '<div class="empty">当前分组暂无通知记录</div>';
      }
    }

    const subtitle = totalCount > 0 ? ('（待发 ' + pendingCount + ' / 共 ' + totalCount + ' 条）') : '';
    openModal(
      '<div class="modal-head"><h3 class="modal-title">eUICC 通知队列' + subtitle + '</h3><div style="display:flex;gap:6px"><button class="btn btn-xs" data-action="notif-refresh"' + (ro || busy ? ' disabled' : '') + '>' + ICONS.refresh + '<span>刷新</span></button><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div></div>' +
      roBanner + busyBanner + confirmBanner + toolbar +
      '<div data-modal-scroll="1" style="max-height:58vh;overflow-y:auto;padding-right:2px">' + body + '</div>' +
      '<div class="modal-foot"><button class="btn" data-action="close-modal">关闭</button></div>',
      'notifications'
    );
  }

  function openNewSMSModal(){
    openModal(
      '<div class="modal-head"><h3 class="modal-title">发送新短信</h3><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div>' +
      '<div class="field"><label for="newSmsTo">收件人号码</label><input id="newSmsTo" class="input mono" placeholder="例如 +8613800138000"></div>' +
      '<div class="field"><label for="newSmsBody">短信内容</label><textarea id="newSmsBody" data-line="' + esc(STATE.snap.status.sms_line_id || '') + '" class="textarea" placeholder="输入短信内容…"></textarea></div>' +
      '<div class="hint" id="newSmsHint"></div><div class="modal-foot"><button class="btn" data-action="close-modal">取消</button><button class="btn btn-primary" data-action="submit-new-sms">发送短信</button></div>',
      'new-sms'
    );
    $('newSmsTo').value = STATE.newSMS.to;
    $('newSmsBody').value = STATE.newSMS.text;
    if(STATE.newSMS.line) $('newSmsBody').dataset.line = STATE.newSMS.line;
    syncSendControls();
  }

  function openMoreSheet(){
    openModal(
      '<div class="modal-head"><h3 class="modal-title">更多</h3><button class="btn btn-xs btn-icon" data-action="close-modal">' + ICONS.close + '</button></div>' +
      '<div class="stack" style="gap:10px">' +
        '<button class="btn btn-block" style="justify-content:flex-start;padding:11px 14px" data-action="goto-tab-close" data-val="config">按卡 VoWiFi 策略与 SOCKS5 代理</button>' +
        '<button class="btn btn-block" style="justify-content:flex-start;padding:11px 14px" data-action="goto-tab-close" data-val="automation">自动化巡检与实时协议日志</button>' +
        '<div class="check-row" style="margin:0"><label>自动刷新频率</label><select id="mobilePollSel" class="select" style="width:120px;padding:6px 8px">' +
          '<option value="5000"' + (STATE.pollMs===5000?' selected':'') + '>5 秒</option>' +
          '<option value="10000"' + (STATE.pollMs===10000?' selected':'') + '>10 秒</option>' +
          '<option value="30000"' + (STATE.pollMs===30000?' selected':'') + '>30 秒</option>' +
          '<option value="0"' + (STATE.pollMs===0?' selected':'') + '>手动</option>' +
        '</select></div>' +
        '<button class="btn btn-danger-soft btn-block" data-action="logout">退出登录</button>' +
      '</div>',
      'more'
    );
  }

  // ==================== ACTIONS & EVENTS ====================
  const MUTATING_ACTIONS = new Set([
    'vowifi-start', 'vowifi-stop', 'reader-refresh', 'switch-slot', 'diag-reset',
    'prof-switch', 'prof-disable', 'submit-download', 'submit-rename', 'submit-delete',
    'notif-refresh', 'notif-send-remove', 'notif-send', 'notif-remove', 'notif-remove-local',
    'notif-clear-toggle', 'notif-send-important', 'notif-clear-sent', 'notif-clear-all-confirm',
    'sms-mark-read', 'send-reply', 'submit-new-sms',
    'call-dial', 'redial', 'call-hangup', 'rec-play', 'rec-download',
    'save-config', 'test-socks5', 'patrol-start', 'patrol-stop'
  ]);

  async function doLogin(){
    const loginBtn = $('loginBtn');
    if(loginBtn.disabled) return;
    const tok = ($('tokenInput').value || '').trim();
    if(!tok){ $('loginErr').textContent = '请输入访问令牌'; return; }
    $('loginErr').textContent = '';
    setBtnLoading(loginBtn);
    const gen = ++STATE.sessionGen;
    STATE.token = tok;
    try{
      const data = await api('GET', '/api/snapshot');
      if(gen !== STATE.sessionGen) return;
      STATE.snap = data;
      STATE.lastSyncAt = Date.now();
      sessionStorage.setItem('simdeck.token', tok);
      if($('rememberToken').checked) localStorage.setItem('simdeck.token', tok);
      else localStorage.removeItem('simdeck.token');
      resetBtn(loginBtn);
      $('loginView').classList.add('hidden');
      $('appShell').classList.remove('hidden');
      $('mobileNav').classList.remove('hidden');
      STATE.lastRenderedTab = '';
      updateChrome();
      renderTab(false);
      requestAnimationFrame(() => syncAllIndicators(true));
      startUptimeTicker();
      scheduleNextPoll();
    }catch(err){
      if(gen !== STATE.sessionGen) return;
      STATE.token = '';
      if(err.status === 401){
        sessionStorage.removeItem('simdeck.token');
        localStorage.removeItem('simdeck.token');
      }
      resetBtn(loginBtn);
      $('loginErr').textContent = err.message || '连接失败';
    }
  }

  function doLogout(reason){
    STATE.sessionGen++;
    if(STATE.cancelDrag) STATE.cancelDrag();
    document.body.classList.remove('kb-open');
    clearTimeout(STATE.pollTimer);
    clearInterval(STATE.tickTimer);
    releaseAudioPlayer();
    STATE.token = '';
    STATE.snap = null;
    STATE.inFlight = false;
    STATE.pendingRefresh = false;
    STATE.lastSyncAt = 0;
    STATE.lastBadgeSig = '';
    STATE.syncFails = 0;
    STATE.busyActions = 0;
    STATE.smsDrafts = {};
    STATE.newSMS = {to:'', text:'', line:''};
    STATE.smsPending.clear();
    STATE.smsRetry.clear();
    STATE.dialDraft = '';
    STATE.smsSearch = '';
    STATE.smsFilter = 'all';
    STATE.logFilter = '';
    STATE.selectedConversation = null;
    STATE.mobileThreadOpen = false;
    STATE.configDirty = false;
    STATE.editingPolicyKey = '';
    STATE.s5TestResult = null;
    STATE.nfCache = {};
    STATE.notifBusyText = '';
    STATE.notifConfirmClearAll = false;
    if($('mainContent')) $('mainContent').innerHTML = '';
    if($('sbVersion')) $('sbVersion').textContent = 'Web Console';
    if($('sbDeviceName')) $('sbDeviceName').textContent = '未连接读卡器';
    if($('sbDeviceMeta')) $('sbDeviceMeta').textContent = '等待同步…';
    if($('tbTitle')) $('tbTitle').textContent = 'SimDeck';
    if($('tbSub')) $('tbSub').textContent = '正在连接…';
    setBadge('navSmsBadge', 0);
    setBadge('ipadSmsBadge', 0);
    setBadge('navNotifBadge', 0);
    if($('mSmsDot')) $('mSmsDot').classList.add('hidden');
    if($('mNotifDot')) $('mNotifDot').classList.add('hidden');
    updateNetHealthUI();
    sessionStorage.removeItem('simdeck.token');
    localStorage.removeItem('simdeck.token');
    closeModal(true);
    $('appShell').classList.add('hidden');
    $('mobileNav').classList.add('hidden');
    $('loginView').classList.remove('hidden');
    if($('tokenInput')) $('tokenInput').value = '';
    $('loginErr').textContent = reason || '';
  }

  async function runAction(btn, action){
    if(['send-reply','submit-new-sms','call-dial','redial'].includes(action)){
      syncSendControls();
      if(!btn || btn.disabled || !btn.isConnected) return;
    }
    const origHTML = (btn && btn.tagName === 'BUTTON') ? btn.innerHTML : null;
    const actionGen = STATE.sessionGen;
    let managedBtn = false;
    let busyHeld = false;
    if(MUTATING_ACTIONS.has(action)){
      STATE.busyActions++;
      busyHeld = true;
    }
    const releaseBusy = () => {
      if(busyHeld){
        busyHeld = false;
        if(actionGen === STATE.sessionGen){
          STATE.busyActions = Math.max(0, STATE.busyActions - 1);
        }
      }
    };
    try{
      switch(action){
        case 'login': await doLogin(); break;
        case 'logout': doLogout(''); break;
        case 'toggle-theme':
          STATE.theme = STATE.theme === 'dark' ? 'light' : 'dark';
          localStorage.setItem('simdeck.theme', STATE.theme);
          applyTheme();
          break;
        case 'toggle-mask':
          STATE.mask = !STATE.mask;
          localStorage.setItem('simdeck.mask', STATE.mask ? '1' : '0');
          applyMaskBtn();
          updateChrome();
          if(!(STATE.tab === 'config' && STATE.configDirty)){
            renderTab(false);
          }
          break;
        case 'refresh-now': {
          managedBtn = true;
          setBtnLoading(btn);
          const ok = await fetchSnapshot(false);
          if(ok){
            setBtnDone(btn);
            toast('已刷新最新状态');
          } else {
            resetBtn(btn);
          }
          break;
        }
        case 'copy': {
          const val = btn.getAttribute('data-val') || '';
          const ok = await copyText(val);
          if(ok) flashCopyBtn(btn);
          toast(ok ? '已复制到剪贴板' : '复制失败，请手动长按选择复制');
          break;
        }
        case 'close-modal': closeModal(); break;
        case 'open-more-sheet': openMoreSheet(); break;
        case 'goto-tab-close':
          closeModal();
          setTab(btn.getAttribute('data-val') || 'overview');
          break;

        case 'vowifi-start':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/vowifi/start');
          setBtnDone(btn);
          toast('已触发 VoWiFi 握手');
          setTimeout(() => fetchSnapshot(true), 600);
          break;
        case 'vowifi-stop':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/vowifi/stop');
          setBtnDone(btn);
          toast('已断开 VoWiFi');
          setTimeout(() => fetchSnapshot(true), 500);
          break;
        case 'reader-refresh':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/reader/refresh');
          setBtnDone(btn);
          toast('正在重新读取读卡器…');
          setTimeout(() => fetchSnapshot(true), 1200);
          break;
        case 'switch-slot':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/slots/switch', { slot_name: btn.getAttribute('data-slot') });
          setBtnDone(btn);
          toast('已切换读卡器卡槽');
          releaseBusy();
          await fetchSnapshot(true);
          break;
        case 'diag-reset':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/diagnostics/reset');
          setBtnDone(btn);
          toast('已重置诊断统计');
          setTimeout(() => fetchSnapshot(true), 620);
          break;

        case 'prof-switch': {
          managedBtn = true;
          setBtnLoading(btn);
          const iccid = btn.getAttribute('data-iccid');
          const autoVo = btn.getAttribute('data-vo') === '1';
          toast(autoVo ? '正在切卡并拉起 VoWiFi…' : '正在切换 eSIM…');
          await api('POST', '/api/profiles/switch', { iccid, auto_vowifi: autoVo });
          setBtnDone(btn);
          toast('切卡完成');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        }
        case 'prof-disable':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/profiles/disable', { iccid: btn.getAttribute('data-iccid') });
          setBtnDone(btn);
          toast('已停用该 Profile');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        case 'open-download': openDownloadModal(); break;
        case 'submit-download': {
          const lpa = ($('lpaInput').value || '').trim();
          const cc = ($('lpaCC').value || '').trim();
          if(!lpa){ toast('请先输入 LPA 激活码'); return; }
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/profiles/download', { lpa, confirmation_code: cc, slot_name: $('downloadTarget').dataset.slot, eid: $('downloadTarget').dataset.eid });
          closeModal();
          toast('已开始写入 eSIM，实时同步日志中…');
          setTimeout(() => fetchSnapshot(true), 500);
          break;
        }
        case 'open-rename':
          openRenameModal(btn.getAttribute('data-iccid'), btn.getAttribute('data-title'));
          break;
        case 'submit-rename': {
          const nickname = ($('renameInput').value || '').trim();
          if(!nickname){ toast('名称不能为空'); return; }
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/profiles/rename', { iccid: btn.getAttribute('data-iccid'), nickname });
          closeModal();
          toast('重命名成功');
          releaseBusy();
          await fetchSnapshot(true);
          break;
        }
        case 'open-delete':
          openDeleteModal(btn.getAttribute('data-iccid'), btn.getAttribute('data-title'));
          break;
        case 'submit-delete':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/profiles/delete', { iccid: btn.getAttribute('data-iccid') });
          closeModal();
          toast('已永久删除 Profile');
          releaseBusy();
          await fetchSnapshot(true);
          break;
        case 'open-notifications':
          STATE.notifConfirmClearAll = false;
          openNotificationsModal();
          break;
        case 'notif-filter':
          STATE.notifFilter = btn.getAttribute('data-val') || 'all';
          openNotificationsModal();
          break;
        case 'notif-refresh': {
          STATE.notifBusyText = '正在从 eUICC 芯片读取通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            await api('POST', '/api/notifications/refresh');
            toast('已刷新通知队列');
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('刷新通知失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-send-remove': {
          STATE.notifBusyText = '正在上报通知并从芯片移除…';
          openNotificationsModal();
          let authExpired = false;
          try {
            const res = await api('POST', '/api/notifications/send', { id: btn.getAttribute('data-id'), remove_after_send: true });
            toast(res && res.removed ? '已上报并从芯片移除' : '已上报通知');
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('操作失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-send': {
          STATE.notifBusyText = '正在向运营商上报通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            await api('POST', '/api/notifications/send', { id: btn.getAttribute('data-id'), remove_after_send: false });
            toast('已上报通知（记录保留为已发）');
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('上报失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-remove': {
          STATE.notifBusyText = '正在删除通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            await api('POST', '/api/notifications/remove', { id: btn.getAttribute('data-id'), force_local: false });
            toast('已删除通知');
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('卡内删除失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-remove-local': {
          STATE.notifBusyText = '正在清除本机记录…';
          openNotificationsModal();
          let authExpired = false;
          try {
            await api('POST', '/api/notifications/remove', { id: btn.getAttribute('data-id'), force_local: true });
            toast('已清除本机通知记录');
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('清除失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-clear-toggle': {
          STATE.notifConfirmClearAll = false;
          STATE.notifBusyText = '正在安全清理全部启用/停用通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            const r = await api('POST', '/api/notifications/remove-batch', { scope: 'toggle' });
            toast(r.failed > 0 ? ('已清理 ' + r.removed + ' 条启停通知，失败 ' + r.failed + ' 条') : ('已安全清理 ' + r.removed + ' 条启用/停用通知'));
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('清理启停通知失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-send-important': {
          STATE.notifConfirmClearAll = false;
          STATE.notifBusyText = '正在批量上报「安装/删除」通知并清理芯片…';
          openNotificationsModal();
          let authExpired = false;
          try {
            const r = await api('POST', '/api/notifications/send-batch', { scope: 'important', remove_after_send: true });
            toast(r.failed > 0 ? ('已上报并清理 ' + r.succeeded + ' 条，失败 ' + r.failed + ' 条') : ('已上报并清理 ' + r.succeeded + ' 条安装/删除通知'));
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('批量上报失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-clear-sent': {
          STATE.notifBusyText = '正在批量清理已发通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            const r = await api('POST', '/api/notifications/remove-batch', { scope: 'sent' });
            toast(r.failed > 0 ? ('已清理 ' + r.removed + ' 条，失败 ' + r.failed + ' 条') : ('已批量清理 ' + r.removed + ' 条已发通知'));
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('批量清理失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }
        case 'notif-clear-all-ask':
          STATE.notifConfirmClearAll = true;
          openNotificationsModal();
          break;
        case 'notif-clear-all-cancel':
          STATE.notifConfirmClearAll = false;
          openNotificationsModal();
          break;
        case 'notif-clear-all-confirm': {
          STATE.notifConfirmClearAll = false;
          STATE.notifBusyText = '正在从 eUICC 芯片批量清空全部通知…';
          openNotificationsModal();
          let authExpired = false;
          try {
            const r = await api('POST', '/api/notifications/remove-batch', { scope: 'all' });
            toast(r.failed > 0 ? ('已清空 ' + r.removed + ' 条，失败 ' + r.failed + ' 条') : ('已清空全部 ' + r.removed + ' 条通知'));
          } catch(e) {
            if(e && e.status === 401){ authExpired = true; throw e; }
            toast('清空失败：' + (e.message || e));
          } finally {
            STATE.notifBusyText = '';
            releaseBusy();
            if(!authExpired && STATE.token){
              await fetchSnapshot(true);
              if(STATE.token && STATE.activeModal === 'notifications') openNotificationsModal();
            }
          }
          break;
        }

        case 'sms-filter':
          captureSegRect('sms');
          STATE.smsFilter = btn.getAttribute('data-val') || 'all';
          renderSMS(false);
          syncSegIndicators(false);
          break;
        case 'select-peer':
          STATE.selectedConversation = btn.getAttribute('data-peer') || null;
          STATE.mobileThreadOpen = true;
          renderSMS(false);
          syncSegIndicators(true);
          break;
        case 'sms-back':
          STATE.mobileThreadOpen = false;
          renderSMS(false);
          syncSegIndicators(true);
          break;
        case 'sms-mark-read':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/sms/mark-read');
          setBtnDone(btn);
          toast('已全部标为已读');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        case 'send-reply': {
          const inp = $('smsReplyInput');
          const text = (inp && inp.value) || '';
          const key = btn.dataset.peer;
          const line = btn.dataset.line;
          const { activeConv } = buildSMSData();
          if(!inp || inp.dataset.conversation !== key || !activeConv || activeConv.key !== key || !line || line !== STATE.snap.status.sms_line_id){
            toast('会话或线路已变化，请刷新后确认');
            renderSMS(false);
            return;
          }
          if(!text.trim()){ toast('请输入短信内容'); return; }
          if(activeConv.line !== line && !window.confirm('原线路不同或无法确认。使用当前在线线路 ' + line.slice(0,6) + ' 回复？')) return;
          managedBtn = true;
          const sent = await postSMS(key, activeConv.peer, text, line, btn);
          if(actionGen !== STATE.sessionGen) return;
          if(STATE.smsDrafts[key] === text) delete STATE.smsDrafts[key];
          if($('smsReplyInput') && $('smsReplyInput').dataset.conversation === key && $('smsReplyInput').value === text){
            $('smsReplyInput').value = '';
            $('smsReplyInput').style.height = '42px';
            updateSMSSegHint('');
            if(sent.conversation_id && STATE.selectedConversation === key) STATE.selectedConversation = sent.conversation_id;
          }
          setBtnDone(btn);
          toast('SMSC 已接受短信，未确认对方收件');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        }
        case 'open-new-sms': openNewSMSModal(); break;
        case 'submit-new-sms': {
          const to = ($('newSmsTo').value || '').trim();
          const bodyInput = $('newSmsBody');
          const text = bodyInput.value || '';
          const line = STATE.snap.status.sms_line_id;
          if(!line){ toast('请先连接发信线路'); return; }
          if(line !== bodyInput.dataset.line && !window.confirm('发信线路已变化。使用当前在线线路 ' + line.slice(0,6) + ' 发送？')) return;
          if(!to || !text.trim()){ toast('请填写收件人与短信内容'); return; }
          managedBtn = true;
          const sent = await postSMS('new', to, text, line, btn);
          if(actionGen !== STATE.sessionGen) return;
          if(STATE.newSMS.to.trim() === to && STATE.newSMS.text === text) STATE.newSMS = {to:'',text:'',line:''};
          if(STATE.activeModal === 'new-sms' && $('newSmsBody')?.value === text && $('newSmsTo').value.trim() === to){
            closeModal();
            STATE.smsSearch = '';
            STATE.smsFilter = 'all';
            STATE.selectedConversation = sent.conversation_id || null;
            STATE.mobileThreadOpen = true;
          } else {
            resetBtn(btn);
          }
          toast('SMSC 已接受短信，未确认对方收件');
          releaseBusy();
          await fetchSnapshot(true);
          break;
        }

        case 'calls-subtab':
          captureSegRect('calls');
          releaseAudioPlayer();
          STATE.callsSubTab = btn.getAttribute('data-val') || 'history';
          renderCalls();
          syncSegIndicators(false);
          break;
        case 'call-dial': {
          const num = ($('dialNumberInput').value || '').trim();
          if(!num){ toast('请输入拨号号码'); return; }
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/calls/dial', { number: num });
          STATE.dialDraft = '';
          setBtnDone(btn);
          toast('正在发起 VoWiFi 呼叫…');
          setTimeout(() => fetchSnapshot(true), 800);
          break;
        }
        case 'redial': {
          const num = btn.getAttribute('data-num');
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/calls/dial', { number: num });
          setBtnDone(btn);
          toast('正在回拨 ' + maskStr(num, 4, 4));
          setTimeout(() => fetchSnapshot(true), 800);
          break;
        }
        case 'call-hangup':
          managedBtn = true;
          setBtnLoading(btn);
          await api('POST', '/api/calls/hangup');
          setBtnDone(btn);
          toast('已挂断通话');
          setTimeout(() => fetchSnapshot(true), 500);
          break;
        case 'rec-play': {
          const id = btn.getAttribute('data-id');
          const gen = STATE.sessionGen;
          btn.disabled = true;
          btn.textContent = '加载中…';
          const resp = await fetch('/api/recordings/audio?id=' + encodeURIComponent(id), {
            headers: { 'Authorization': 'Bearer ' + STATE.token },
            cache: 'no-store'
          });
          if(gen !== STATE.sessionGen || !STATE.token) return;
          if(resp.status === 401){ doLogout('令牌已失效，请重新登录'); return; }
          if(!resp.ok) throw new Error('录音加载失败 (' + resp.status + ')');
          const blob = await resp.blob();
          if(gen !== STATE.sessionGen || !STATE.token || !STATE.snap || STATE.tab !== 'calls' || STATE.callsSubTab !== 'recordings'){
            return;
          }
          releaseAudioPlayer();
          STATE.activeAudioURL = URL.createObjectURL(blob);
          STATE.playingRecId = id;
          renderCalls();
          const audioEl = $('activeRecAudio');
          if(audioEl){
            audioEl.play().catch(() => toast('音频已加载，请点击播放按钮'));
          }
          break;
        }
        case 'rec-download': {
          const id = btn.getAttribute('data-id');
          const name = btn.getAttribute('data-name') || 'recording.wav';
          const gen = STATE.sessionGen;
          btn.disabled = true;
          const resp = await fetch('/api/recordings/audio?id=' + encodeURIComponent(id) + '&download=1', {
            headers: { 'Authorization': 'Bearer ' + STATE.token },
            cache: 'no-store'
          });
          if(gen !== STATE.sessionGen || !STATE.token) return;
          if(resp.status === 401){ doLogout('令牌已失效，请重新登录'); return; }
          if(!resp.ok) throw new Error('录音下载失败');
          const blob = await resp.blob();
          if(gen !== STATE.sessionGen || !STATE.token) return;
          const url = URL.createObjectURL(blob);
          const a = document.createElement('a');
          a.href = url; a.download = name;
          document.body.appendChild(a); a.click(); a.remove();
          setTimeout(() => URL.revokeObjectURL(url), 5000);
          toast('已开始下载 ' + name);
          btn.disabled = false;
          break;
        }

        case 'save-config': {
          managedBtn = true;
          setBtnLoading(btn);
          const clearPwdEl = $('cfgS5ClearPwd');
          const payload = {
            expected_policy_key: STATE.editingPolicyKey,
            device_model_preset: $('cfgPreset').value,
            custom_imei: $('cfgImei').value.trim(),
            custom_epdg: $('cfgEpdg').value.trim(),
            custom_ims_domain: $('cfgIms').value.trim(),
            custom_pcscf: $('cfgPcscf').value.trim(),
            custom_apn: $('cfgApn').value.trim() || 'ims',
            custom_smsc: $('cfgSmsc').value.trim(),
            use_doh_bypass: $('cfgDoh').checked,
            keepalive_seconds: Math.max(10, Math.min(60, parseInt($('cfgKa').value, 10) || 20)),
            auto_reconnect_enabled: $('cfgAutoRec').checked,
            auto_reconnect_max: Math.max(1, Math.min(5, parseInt($('cfgRecMax').value, 10) || 3)),
            socks5_enabled: $('cfgS5En').checked,
            socks5_host: $('cfgS5Host').value.trim(),
            socks5_port: Math.max(1, Math.min(65535, parseInt($('cfgS5Port').value, 10) || 1080)),
            socks5_username: $('cfgS5User').value.trim(),
            clear_socks5_password: !!(clearPwdEl && clearPwdEl.checked)
          };
          const pwd = $('cfgS5Pass').value;
          if(pwd) payload.socks5_password = pwd;
          await api('POST', '/api/config', payload);
          STATE.configDirty = false;
          STATE.s5TestResult = null;
          setBtnDone(btn);
          toast('当前卡策略已保存');
          setTimeout(() => fetchSnapshot(true), 680);
          break;
        }

        case 'test-socks5': {
          const host = ($('cfgS5Host') && $('cfgS5Host').value || '').trim();
          if(!host){ toast('请先填写 SOCKS5 代理地址'); return; }
          managedBtn = true;
          setBtnLoading(btn);
          const clearPwdEl = $('cfgS5ClearPwd');
          const res = await api('POST', '/api/config/test-socks5', {
            socks5_host: host,
            socks5_port: parseInt($('cfgS5Port').value, 10) || 1080,
            socks5_username: $('cfgS5User').value.trim(),
            socks5_password: $('cfgS5Pass').value,
            clear_socks5_password: !!(clearPwdEl && clearPwdEl.checked)
          });
          const summaryText = res.summary || (res.ok ? '连通成功' : '连通失败');
          STATE.s5TestResult = { policyKey: STATE.editingPolicyKey || '', ok: !!res.ok, text: summaryText };
          const out = $('s5TestOut');
          if(out){
            out.classList.remove('hidden');
            out.textContent = summaryText;
            out.style.color = res.ok ? 'var(--green-text)' : 'var(--red)';
            out.style.fontWeight = '600';
          }
          if(res.ok) setBtnDone(btn);
          else resetBtn(btn);
          toast(res.ok ? 'SOCKS5 UDP 连通成功' : 'SOCKS5 UDP 测试失败');
          break;
        }

        case 'patrol-start': {
          managedBtn = true;
          setBtnLoading(btn);
          const res = await api('POST', '/api/patrol/start');
          setBtnDone(btn);
          toast(res.message || '已启动多卡巡检');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        }
        case 'patrol-stop':
          managedBtn = true;
          setBtnLoading(btn);
          const stop = await api('POST', '/api/patrol/stop');
          setBtnDone(btn);
          toast(stop.message || '已请求停止巡检');
          setTimeout(() => fetchSnapshot(true), 620);
          break;
        case 'log-src':
          captureSegRect('logs');
          STATE.logSource = btn.getAttribute('data-val') || 'vowifi';
          renderAutomation(false);
          syncSegIndicators(false);
          break;
        case 'copy-logs': {
          const term = $('logTerm');
          const ok = await copyText(term ? (term.textContent || '') : '');
          if(ok) flashCopyBtn(btn);
          toast(ok ? '日志已复制' : '复制失败，请手动选择复制');
          break;
        }
      }
    }catch(err){
      if(managedBtn) resetBtn(btn);
      if(actionGen !== STATE.sessionGen) return;
      if(err && err.status === 401){
        doLogout(err.message || '访问令牌已失效，请重新登录');
        return;
      }
      toast(err.message || '操作失败');
    }finally{
      releaseBusy();
      if(!managedBtn && btn && btn.tagName === 'BUTTON' && document.body.contains(btn)){
        if(origHTML !== null && action === 'rec-play'){
          btn.innerHTML = origHTML;
        }
        if(action !== 'login'){
          btn.disabled = false;
        }
      }
      syncSendControls();
    }
  }

  // ==================== LIQUID GLASS SHEEN & DND-KIT POINTER SORT ====================
  let activeGlassEl = null;
  document.addEventListener('pointermove', (e) => {
    const g = e.target && e.target.closest ? e.target.closest('.lg-glass') : null;
    if(activeGlassEl && activeGlassEl !== g){
      activeGlassEl.classList.remove('lg-hover');
      activeGlassEl = null;
    }
    if(g && !prefersReducedMotion()){
      activeGlassEl = g;
      const r = g.getBoundingClientRect();
      g.style.setProperty('--gx', (e.clientX - r.left).toFixed(1) + 'px');
      g.style.setProperty('--gy', (e.clientY - r.top).toFixed(1) + 'px');
      g.classList.add('lg-hover');
    }
  }, { passive: true });
  document.addEventListener('pointercancel', () => {
    if(activeGlassEl){ activeGlassEl.classList.remove('lg-hover'); activeGlassEl = null; }
  });

  // dnd kit inspired vertical pointer sortable with DragOverlay + closestCenter + FLIP settle
  document.addEventListener('pointerdown', (e) => {
    if(STATE.isDragging) return;
    const handle = e.target && e.target.closest ? e.target.closest('.drag-handle') : null;
    if(!handle) return;
    if(e.pointerType === 'mouse' && e.button !== 0) return;
    const row = handle.closest('.prof-row');
    const list = row && row.closest('#esimProfileList');
    if(!row || !list) return;
    const allRows = Array.from(list.querySelectorAll('.prof-row'));
    if(allRows.length <= 1) return;

    e.preventDefault();
    const dragPointerId = e.pointerId;
    try{ handle.setPointerCapture(dragPointerId); }catch(_){}
    STATE.isDragging = true;
    const startOrder = allRows.map(el => el.getAttribute('data-iccid') || '').join(',');
    const originRect = row.getBoundingClientRect();
    const startY = e.clientY;
    let curDY = 0;
    let settled = false;

    const overlay = row.cloneNode(true);
    overlay.classList.add('drag-overlay');
    overlay.style.left = originRect.left + 'px';
    overlay.style.top = originRect.top + 'px';
    overlay.style.width = originRect.width + 'px';
    overlay.style.transform = 'translate3d(0,0,0) scale(1.018)';
    document.body.appendChild(overlay);

    list.classList.add('is-dragging-list');
    row.classList.add('is-drag-ghost');

    const cleanupDOM = () => {
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', finishDrag);
      window.removeEventListener('pointercancel', finishDrag);
      try{ handle.releasePointerCapture(dragPointerId); }catch(_){}
      if(overlay.parentNode) overlay.remove();
      row.classList.remove('is-drag-ghost');
      list.classList.remove('is-dragging-list');
      STATE.isDragging = false;
      STATE.cancelDrag = null;
    };

    STATE.cancelDrag = () => {
      settled = true;
      cleanupDOM();
    };

    const onMove = (ev) => {
      if(ev.pointerId !== dragPointerId || settled) return;
      ev.preventDefault();
      curDY = ev.clientY - startY;
      overlay.style.transform = 'translate3d(0,' + curDY.toFixed(1) + 'px,0) scale(1.018)';

      const overlayMid = originRect.top + curDY + originRect.height / 2;
      const siblings = Array.from(list.querySelectorAll('.prof-row')).filter(el => el !== row);
      let insertBeforeEl = null;
      for(const sib of siblings){
        const r = sib.getBoundingClientRect();
        if(overlayMid < r.top + r.height / 2){
          insertBeforeEl = sib;
          break;
        }
      }
      const needsMove = insertBeforeEl ? (row.nextElementSibling !== insertBeforeEl) : (list.lastElementChild !== row);
      if(needsMove){
        const before = flipCapture(siblings);
        if(insertBeforeEl) list.insertBefore(row, insertBeforeEl);
        else list.appendChild(row);
        flipPlay(before, 260, 'var(--ease-spring-soft)');
      }
    };

    const finishDrag = (ev) => {
      if(ev && ev.pointerId !== dragPointerId) return;
      if(settled) return;
      settled = true;
      window.removeEventListener('pointermove', onMove);
      window.removeEventListener('pointerup', finishDrag);
      window.removeEventListener('pointercancel', finishDrag);
      try{ handle.releasePointerCapture(dragPointerId); }catch(_){}

      const finalRect = row.getBoundingClientRect();
      const targetDY = finalRect.top - originRect.top;
      const fromDY = curDY;

      const commit = () => {
        if(overlay.parentNode) overlay.remove();
        row.classList.remove('is-drag-ghost');
        list.classList.remove('is-dragging-list');
        STATE.isDragging = false;
        STATE.cancelDrag = null;
        if(!document.body.contains(list)) return;
        const nextOrder = Array.from(list.querySelectorAll('.prof-row'))
          .map(el => el.getAttribute('data-iccid') || '')
          .filter(Boolean);
        if(nextOrder.join(',') !== startOrder){
          STATE.esimOrder = nextOrder;
          try{ localStorage.setItem('simdeck.esimOrder', JSON.stringify(nextOrder)); }catch(_){}
          toast('已保存卡片排序');
        }
      };

      if(prefersReducedMotion()){
        commit();
        return;
      }
      const startTime = performance.now();
      const dur = 230;
      const step = (now) => {
        if(!overlay.parentNode){ STATE.isDragging = false; STATE.cancelDrag = null; return; }
        const p = Math.min(1, (now - startTime) / dur);
        const eased = EASE_SPRING_SOFT(p);
        const y = fromDY + (targetDY - fromDY) * eased;
        const sc = 1.018 - 0.018 * eased;
        overlay.style.transform = 'translate3d(0,' + y.toFixed(2) + 'px,0) scale(' + sc.toFixed(4) + ')';
        if(p < 1) requestAnimationFrame(step);
        else commit();
      };
      requestAnimationFrame(step);
    };

    window.addEventListener('pointermove', onMove, { passive: false });
    window.addEventListener('pointerup', finishDrag);
    window.addEventListener('pointercancel', finishDrag);
  });

  window.addEventListener('resize', () => syncAllIndicators(true));

  document.addEventListener('pointerdown', (e) => {
    STATE.backdropPressInsideModal = !!(e.target && e.target.closest && e.target.closest('.modal'));
  });

  const modalBackdropEl = $('modalBackdrop');
  if(modalBackdropEl){
    modalBackdropEl.addEventListener('click', (e) => {
      if(e.target === modalBackdropEl && !STATE.backdropPressInsideModal){
        closeModal();
      }
      STATE.backdropPressInsideModal = false;
    });
  }

  document.addEventListener('click', (e) => {
    const tabBtn = e.target.closest('[data-tab]');
    if(tabBtn){
      setTab(tabBtn.getAttribute('data-tab'));
      return;
    }
    const actEl = e.target.closest('[data-action]');
    if(actEl){
      runAction(actEl, actEl.getAttribute('data-action'));
    }
  });

  document.addEventListener('compositionstart', () => { STATE.composing = true; });
  document.addEventListener('compositionend', (e) => {
    STATE.composing = false;
    const t = e.target;
    if(t.id === 'smsSearchInput'){ STATE.smsSearch = t.value; updateSMSListsInPlace(); }
    else if(t.id === 'logFilterInput'){ STATE.logFilter = t.value; updateLogsInPlace(); }
  });

  document.addEventListener('input', (e) => {
    const t = e.target;
    if(t.id === 'smsSearchInput'){
      STATE.smsSearch = t.value;
      if(!STATE.composing) updateSMSListsInPlace();
    } else if(t.id === 'smsReplyInput'){
      if(t.dataset.conversation) STATE.smsDrafts[t.dataset.conversation] = t.value;
      t.style.height = 'auto';
      t.style.height = Math.min(110, Math.max(42, t.scrollHeight)) + 'px';
      updateSMSSegHint(t.value);
    } else if(t.id === 'newSmsTo' || t.id === 'newSmsBody'){
      STATE.newSMS = {to:$('newSmsTo').value, text:$('newSmsBody').value, line:$('newSmsBody').dataset.line};
      syncSendControls();
    } else if(t.id === 'dialNumberInput'){
      syncSendControls();
      STATE.dialDraft = t.value;
    } else if(t.id === 'logFilterInput'){
      STATE.logFilter = t.value;
      if(!STATE.composing) updateLogsInPlace();
    } else if(t.closest('#cfgForm')){
      STATE.configDirty = true;
    }
  });

  document.addEventListener('change', (e) => {
    const t = e.target;
    if(t.id === 'pollSelect' || t.id === 'tbPollSelect' || t.id === 'mobilePollSel'){
      STATE.pollMs = parseInt(t.value, 10) || 0;
      localStorage.setItem('simdeck.poll', String(STATE.pollMs));
      syncPollSelectors();
      scheduleNextPoll();
      toast(STATE.pollMs ? ('自动刷新已设为 ' + (STATE.pollMs/1000) + 's') : '已切换为手动刷新');
    } else if(t.closest('#cfgForm')){
      STATE.configDirty = true;
    }
  });

  document.addEventListener('keydown', (e) => {
    if(e.target.id === 'tokenInput' && e.key === 'Enter' && !$('loginBtn').disabled){ doLogin(); }
    if(e.target.id === 'renameInput' && e.key === 'Enter'){
      e.preventDefault();
      const saveBtn = document.querySelector('[data-action="submit-rename"]');
      if(saveBtn && !saveBtn.disabled) saveBtn.click();
    }
    if(e.target.id === 'smsReplyInput' && e.key === 'Enter' && (e.metaKey || e.ctrlKey)){
      e.preventDefault();
      const sendBtn = document.querySelector('[data-action="send-reply"]');
      if(sendBtn && !sendBtn.disabled) sendBtn.click();
    }
    if(e.target.id === 'newSmsBody' && e.key === 'Enter' && (e.metaKey || e.ctrlKey)){
      e.preventDefault();
      const b = document.querySelector('[data-action="submit-new-sms"]');
      if(b && !b.disabled) b.click();
    }
    if(e.target.id === 'lpaInput' && e.key === 'Enter' && (e.metaKey || e.ctrlKey)){
      const b = document.querySelector('[data-action="submit-download"]');
      if(b && !b.disabled) b.click();
    }
    if(e.key === 'Escape' && !$('modalBackdrop').classList.contains('hidden')) closeModal();
  });

  // Mobile soft keyboard viewport fit (hides floating bottom pill while typing on iPhone)
  function syncVisualViewport(){
    if(window.visualViewport){
      document.documentElement.style.setProperty('--vvh', Math.round(window.visualViewport.height) + 'px');
    }
  }
  if(window.visualViewport){
    syncVisualViewport();
    window.visualViewport.addEventListener('resize', syncVisualViewport);
  }
  let kbTimer = null;
  const isTextField = (el) => !!(el && (el.tagName === 'TEXTAREA' || (el.tagName === 'INPUT' && !['checkbox','radio','button','submit'].includes(el.type))));
  document.addEventListener('focusin', (e) => {
    if(window.innerWidth <= 767 && isTextField(e.target)){
      clearTimeout(kbTimer);
      document.body.classList.add('kb-open');
      syncVisualViewport();
    }
  });
  document.addEventListener('focusout', () => {
    clearTimeout(kbTimer);
    kbTimer = setTimeout(() => {
      if(!isTextField(document.activeElement)){
        document.body.classList.remove('kb-open');
        syncVisualViewport();
      }
    }, 120);
  });

  document.addEventListener('visibilitychange', () => {
    if(!document.hidden && STATE.token) fetchSnapshot(true);
    else clearTimeout(STATE.pollTimer);
  });

  window.addEventListener('online', () => {
    if(STATE.token) fetchSnapshot(true);
  });

  applyTheme();
  applyMaskBtn();
  syncPollSelectors();
  const savedTok = sessionStorage.getItem('simdeck.token') || localStorage.getItem('simdeck.token') || '';
  if(savedTok){
    $('tokenInput').value = savedTok;
    $('rememberToken').checked = !!localStorage.getItem('simdeck.token');
    doLogin();
  }
})();
</script>
</body>
</html>
"""#
}
