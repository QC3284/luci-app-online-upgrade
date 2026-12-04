"use strict";
"require view";
"require fs";

return view.extend({
	handleSave: null,
	handleSaveApply: null,
	handleReset: null,

	render: function() {
		var timer = null;
		var latest = null;
		var busy = false;
		var downloadStarted = false;
		var flashing = false;

		function byId(id) { return document.getElementById(id); }
		function setText(id, value) { var el = byId(id); if (el) el.textContent = value; }
		function showResult(message, isError) {
			var el = byId("upgrade-result");
			if (!el) return;
			el.style.display = "block";
			el.style.color = isError ? "#d32f2f" : "";
			el.textContent = message;
		}
		function setProgress(percent) {
			var bar = byId("progress-bar");
			var label = byId("progress-label");
			if (bar) bar.style.width = percent + "%";
			if (label) label.textContent = percent + "%";
		}
		function formatSize(bytes) {
			var n = parseInt(bytes, 10);
			if (isNaN(n) || n <= 0) return "";
			return (n / 1024 / 1024).toFixed(1) + " MB";
		}
		function formatTs(value) {
			var ts = String(value || "");
			if (ts.length < 12) return ts;
			return ts.substring(0, 4) + "-" + ts.substring(4, 6) + "-" + ts.substring(6, 8) + " " +
				ts.substring(8, 10) + ":" + ts.substring(10, 12);
		}
		function stopPoll() {
			if (timer) { clearInterval(timer); timer = null; }
		}
		function readProgress() {
			return fs.read("/tmp/online-upgrade-status").then(function(data) {
				var out = {};
				String(data || "").split("\n").forEach(function(line) {
					var i = line.indexOf("=");
					if (i > 0) out[line.substring(0, i)] = line.substring(i + 1);
				});
				return out;
			}).catch(function() { return {}; });
		}
		function setButtons(checkDisabled, upgradeVisible, flashVisible) {
			var check = byId("btn-check");
			var upgrade = byId("btn-upgrade");
			var flash = byId("btn-flash");
			if (check) check.disabled = checkDisabled;
			if (upgrade) upgrade.style.display = upgradeVisible ? "inline-block" : "none";
			if (flash) flash.style.display = flashVisible ? "inline-block" : "none";
		}
		function showFlashButton() {
			setButtons(false, false, true);
			setText("check-result", "固件已下载，等待刷写");
		}
		function showOverlay() {
			if (byId("reboot-overlay")) return;
			var seconds = 120;
			var overlay = E("div", {
				id: "reboot-overlay",
				style: "position:fixed;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,.85);z-index:9999;display:flex;flex-direction:column;align-items:center;justify-content:center;color:#fff;font-family:sans-serif;"
			}, [
				E("div", { style: "font-size:28px;font-weight:600;margin-bottom:10px;" }, "路由器正在重启"),
				E("div", { style: "font-size:14px;color:#aaa;margin-bottom:20px;" }, "固件已交给 sysupgrade，配置按选择处理。请勿断电。"),
				E("div", { id: "reboot-countdown", style: "font-size:48px;font-weight:700;" }, String(seconds)),
				E("button", {
					style: "margin-top:24px;padding:10px 30px;font-size:16px;border:2px solid #4CAF50;background:transparent;color:#4CAF50;border-radius:8px;cursor:pointer;",
					click: function() { window.location.reload(); }
				}, "立即刷新")
			]);
			document.body.appendChild(overlay);
			var countdown = byId("reboot-countdown");
			var clock = setInterval(function() {
				seconds--;
				if (countdown) countdown.textContent = String(seconds);
				if (seconds <= 0) { clearInterval(clock); window.location.reload(); }
			}, 1000);
		}
		function applyProgress(p) {
			var percent = parseInt(p.percent || "0", 10);
			if (isNaN(percent)) percent = 0;
			if (percent < 0) percent = 0;
			if (percent > 100) percent = 100;
			var state = p.state || "idle";
			if (state !== "idle") {
				var area = byId("progress-area");
				if (area) area.style.display = "block";
			}
			setProgress(percent);
			setText("progress-text", p.message || "");
			if (state === "done") {
				stopPoll();
				setProgress(100);
				busy = false;
				setButtons(false, false, false);
				if (downloadStarted && !flashing) {
					downloadStarted = false;
					startFlash();
				} else {
					showFlashButton();
					showResult("固件已下载并通过大小、SHA256 与格式校验。", false);
				}
			} else if (state === "failed") {
				stopPoll();
				busy = false;
				downloadStarted = false;
				setButtons(false, false, false);
				showResult(p.message || "下载或校验失败", true);
			} else if (state === "rebooting") {
				stopPoll();
				setProgress(100);
				showOverlay();
			}
		}
		function pollProgress() { readProgress().then(applyProgress); }
		function startPoll() {
			stopPoll();
			timer = setInterval(pollProgress, 1000);
			pollProgress();
		}
		function runCheck() {
			if (busy) return;
			busy = true;
			setButtons(true, false, false);
			setText("check-result", "检查中...");
			showResult("正在读取 OTA 更新清单...", false);
			fs.exec("/usr/bin/online-upgrade.sh", ["check"]).then(function(r) {
				busy = false;
				setButtons(false, false, false);
				var data = null;
				try { data = JSON.parse(String(r.stdout || "").trim()); } catch (e) { data = null; }
				if (!data) {
					setText("check-result", "检查失败");
					showResult("检查失败：脚本没有返回有效 JSON。", true);
					return;
				}
				if (!data.ok) {
					setText("check-result", "检查失败");
					showResult(data.message || "检查更新失败", true);
					return;
				}
				latest = data.latest;
				setText("latest-ver", latest.tag || "-");
				setText("latest-size", formatSize(latest.size));
				if (data.update) {
					setText("check-result", "发现新固件");
					setButtons(false, true, false);
					showResult("发现新固件：" + latest.tag + "\n" + (latest.image || ""), false);
				} else {
					setText("check-result", "已是最新版本");
					setButtons(false, false, false);
					showResult("当前已是最新版本。", false);
				}
			}).catch(function(e) {
				busy = false;
				setButtons(false, false, false);
				setText("check-result", "检查失败");
				showResult("检查失败：" + (e.message || e), true);
			});
		}
		function startDownload() {
			if (busy || !latest) return;
			if (!confirm("下载并刷写固件？\n\n固件会先校验大小与 SHA256，再交给 sysupgrade。\n请勿断电。")) return;
			busy = true;
			downloadStarted = true;
			setButtons(true, false, false);
			var area = byId("progress-area");
			if (area) area.style.display = "block";
			setProgress(0);
			setText("progress-text", "正在启动下载...");
			fs.exec("/usr/bin/online-upgrade.sh", ["background", "download"]).then(function(r) {
				var data = null;
				try { data = JSON.parse(String(r.stdout || "").trim()); } catch (e) { data = null; }
				if (!data || !data.ok) {
					busy = false;
					downloadStarted = false;
					showResult((data && data.message) || "无法启动下载", true);
					setButtons(false, true, false);
					return;
				}
				startPoll();
			}).catch(function(e) {
				busy = false;
				downloadStarted = false;
				showResult("无法启动下载：" + (e.message || e), true);
				setButtons(false, true, false);
			});
		}
		function startFlash() {
			if (flashing) return;
			flashing = true;
			setButtons(true, false, false);
			setText("progress-text", "正在调用 sysupgrade...");
			var keep = byId("keep-config");
			var arg = (keep && keep.checked) ? "--keep" : "--no-keep";
			fs.exec("/usr/bin/online-upgrade.sh", ["flash", arg]).then(function(r) {
				var data = null;
				try { data = JSON.parse(String(r.stdout || "").trim()); } catch (e) { data = null; }
				if (!data || !data.ok) {
					flashing = false;
					setButtons(false, false, true);
					showResult((data && data.message) || "刷写失败", true);
					return;
				}
				showOverlay();
			}).catch(function(e) {
				flashing = false;
				setButtons(false, false, true);
				showResult("刷写失败：" + (e.message || e), true);
			});
		}
		function loadCurrent() {
			fs.read("/etc/firmware-build-info").then(function(data) {
				var parts = String(data || "").trim().split(/\s+/);
				if (parts.length >= 2 && /^[0-9]{8,}$/.test(parts[1])) {
					setText("cur-device", parts[0] || "-");
					setText("cur-version", formatTs(parts[1]));
					setText("cur-run", parts[2] ? "#" + parts[2] : "");
				} else {
					setText("cur-device", "未知");
				}
			}).catch(function() { setText("cur-device", "未知"); });
		}

		setTimeout(function() {
			loadCurrent();
			readProgress().then(function(p) {
				if (p.state === "downloading") startPoll();
				else if (p.state === "done") applyProgress(p);
				else if (p.state === "rebooting") showOverlay();
			});
		}, 50);

		return E("div", { "class": "cbi-map" }, [
			E("h2", { "class": "cbi-page-title" }, "固件在线升级"),
			E("div", { "class": "cbi-section", style: "margin-bottom:16px;padding:20px;" }, [
				E("div", { style: "font-size:18px;font-weight:600;margin-bottom:12px;" }, "固件状态"),
				E("div", { style: "font-size:14px;line-height:1.9;margin-bottom:12px;" }, [
					E("div", {}, [
						E("span", { style: "color:#666;display:inline-block;width:80px;" }, "当前版本"),
						E("span", { id: "cur-device", style: "font-weight:600;" }, "加载中..."),
						E("span", { id: "cur-version", style: "color:#888;margin-left:8px;font-size:13px;" }, ""),
						E("span", { id: "cur-run", style: "color:#aaa;margin-left:4px;font-size:11px;" }, "")
					]),
					E("div", {}, [
						E("span", { style: "color:#666;display:inline-block;width:80px;" }, "最新版本"),
						E("span", { id: "latest-ver" }, "-"),
						E("span", { id: "latest-size", style: "color:#888;margin-left:8px;font-size:12px;" }, "")
					])
				]),
				E("div", { style: "display:flex;gap:10px;align-items:center;flex-wrap:wrap;" }, [
					E("button", { id: "btn-check", "class": "btn cbi-button-action", click: runCheck }, "检查更新"),
					E("button", { id: "btn-upgrade", "class": "btn cbi-button-action important", style: "display:none;", click: startDownload }, "下载并升级"),
					E("button", { id: "btn-flash", "class": "btn cbi-button-action important", style: "display:none;", click: startFlash }, "刷写已下载固件"),
					E("label", { style: "font-size:13px;color:#555;display:inline-flex;align-items:center;gap:4px;" }, [
						E("input", { id: "keep-config", type: "checkbox", checked: "checked" }),
						"保留配置"
					]),
					E("span", { id: "check-result", style: "color:#888;font-size:12px;" }, "")
				])
			]),
			E("div", { id: "progress-area", style: "display:none;margin-bottom:16px;" }, [
				E("div", { "class": "cbi-section", style: "padding:20px;" }, [
					E("div", { style: "font-size:14px;font-weight:600;margin-bottom:10px;" }, "下载与刷写进度"),
					E("div", { style: "height:24px;background:#e9ecef;border-radius:12px;overflow:hidden;position:relative;" }, [
						E("div", { id: "progress-bar", style: "width:0%;height:100%;background:linear-gradient(90deg,#4CAF50,#8BC34A);transition:width .3s ease;" }),
						E("div", { id: "progress-label", style: "position:absolute;top:0;left:0;right:0;height:24px;line-height:24px;text-align:center;font-size:12px;font-weight:600;color:#333;" }, "0%")
					]),
					E("div", { id: "progress-text", style: "margin-top:8px;font-size:13px;color:#666;" }, "")
				])
			]),
			E("pre", { id: "upgrade-result", style: "background:var(--cbi-section-bg,#1e1e1e);color:#d4d4d4;padding:20px;border-radius:6px;overflow:auto;max-height:400px;font-size:13px;white-space:pre-wrap;display:none;border:1px solid var(--cbi-section-border,#ddd);box-sizing:border-box;width:100%;" }, "")
		]);
	}
});
