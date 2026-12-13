import Clutter from 'gi://Clutter';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import GObject from 'gi://GObject';
import Meta from 'gi://Meta';
import Pango from 'gi://Pango';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const MAX_CLIPBOARD_BYTES = 10 * 1024 * 1024;
const IPC_SPILL = 256 * 1024;
const RECONNECT_DELAY_SEC = 3;

// St.Clipboard 一次只能挂一种 MIME。多种格式时用内存选择源同时提供，失败再退回第一种。
const MacBridgeClipSource = GObject.registerClass(
class MacBridgeClipSource extends Meta.SelectionSource {
    _init(items) {
        super._init();
        this._items = items;
        this._streams = new Map();
    }

    vfunc_get_mimetypes() {
        return this._items.map(item => item.mime);
    }

    vfunc_read_async(mime, cancellable, callback) {
        const item = this._items.find(entry => entry.mime === mime);
        const task = Gio.Task.new(this, cancellable, callback);
        if (!item) {
            task.return_new_error_literal(Gio.IOErrorEnum, Gio.IOErrorEnum.NOT_FOUND, 'mime missing');
            return;
        }
        // 按 Gio.Task 关联流，避免并发请求多种 MIME 时互相覆盖。
        this._streams.set(task, Gio.MemoryInputStream.new_from_bytes(item.bytes));
        task.return_boolean(true);
    }

    vfunc_read_finish(result) {
        const stream = this._streams.get(result);
        this._streams.delete(result);
        result.propagate_boolean();
        if (!stream)
            throw new Error('clipboard read failed');
        return stream;
    }
});

// 大块剪贴板只声明 MIME。真正读取时才向守护进程拉取，避免历史工具把正文提前拷进 GJS。
const MacBridgeLazySource = GObject.registerClass(
class MacBridgeLazySource extends Meta.SelectionSource {
    _init(offer, requestPull) {
        super._init();
        this._offer = offer;
        this._requestPull = requestPull;
        this._streams = new Map();
        this._waiters = new Map();
        this._cached = null;
        this._pullSent = false;
    }

    vfunc_get_mimetypes() {
        return this._mimes();
    }

    _mimes() {
        const offer = this._offer;
        const mimes = [];
        if (offer.kind === 'files') {
            mimes.push('x-special/gnome-copied-files', 'text/uri-list');
        } else if (offer.kind === 'rtf' || offer.mime === 'text/html') {
            mimes.push('text/html');
            if (offer.text_fallback)
                mimes.push('text/plain;charset=utf-8');
        } else if (offer.kind === 'image') {
            mimes.push(offer.mime || 'image/png');
        } else {
            mimes.push(offer.mime || 'text/plain;charset=utf-8');
        }
        if (offer.transient)
            mimes.push('x-kde-passwordManagerHint');
        return mimes;
    }

    vfunc_read_async(mime, _cancellable, callback) {
        const task = Gio.Task.new(this, null, callback);
        if (mime === 'x-kde-passwordManagerHint') {
            this._streams.set(task, this._memoryStream('secret'));
            task.return_boolean(true);
            return;
        }
        if (mime.startsWith('text/plain') &&
            (this._offer.kind === 'rtf' || this._offer.mime === 'text/html') &&
            this._offer.text_fallback) {
            this._streams.set(task, this._memoryStream(this._offer.text_fallback));
            task.return_boolean(true);
            return;
        }
        if (!this._mimes().includes(mime)) {
            task.return_new_error_literal(Gio.IOErrorEnum, Gio.IOErrorEnum.NOT_FOUND, 'mime missing');
            return;
        }
        if (this._cached && this._cached.offer_id === this._offer.offer_id) {
            this._resolveTask(task, mime, this._cached, null);
            return;
        }
        const waiter = {task, mime, timer: 0};
        const list = this._waiters.get(this._offer.offer_id) || [];
        list.push(waiter);
        this._waiters.set(this._offer.offer_id, list);
        waiter.timer = GLib.timeout_add_seconds(GLib.PRIORITY_DEFAULT, 20, () => {
            waiter.timer = 0;
            this._failWaiter(waiter, 'timeout');
            return GLib.SOURCE_REMOVE;
        });
        if (!this._pullSent) {
            this._pullSent = true;
            this._requestPull(this._offer.offer_id, mime);
        }
    }

    vfunc_read_finish(result) {
        const stream = this._streams.get(result);
        this._streams.delete(result);
        result.propagate_boolean();
        if (!stream)
            throw new Error('clipboard read failed');
        return stream;
    }

    complete(msg) {
        if (!msg || msg.offer_id !== this._offer.offer_id)
            return;
        if (msg.error)
            this._pullSent = false;
        else
            this._cached = msg;
        const list = this._waiters.get(msg.offer_id) || [];
        this._waiters.delete(msg.offer_id);
        for (const waiter of list)
            this._resolveTask(waiter.task, waiter.mime, msg, waiter);
    }

    cancelAll() {
        for (const list of this._waiters.values()) {
            for (const waiter of list)
                this._failWaiter(waiter, 'cancelled');
        }
        this._waiters.clear();
    }

    _resolveTask(task, mime, msg, waiter) {
        if (waiter?.timer) {
            GLib.source_remove(waiter.timer);
            waiter.timer = 0;
        }
        if (msg.error) {
            task.return_new_error_literal(Gio.IOErrorEnum, Gio.IOErrorEnum.FAILED, String(msg.error));
            return;
        }
        try {
            this._streams.set(task, this._streamFor(mime, msg));
            task.return_boolean(true);
        } catch (err) {
            task.return_new_error_literal(Gio.IOErrorEnum, Gio.IOErrorEnum.FAILED, String(err));
        }
    }

    _failWaiter(waiter, message) {
        const id = this._offer.offer_id;
        const list = this._waiters.get(id) || [];
        this._waiters.set(id, list.filter(item => item !== waiter));
        if (waiter.timer) {
            GLib.source_remove(waiter.timer);
            waiter.timer = 0;
        }
        try {
            waiter.task.return_new_error_literal(Gio.IOErrorEnum, Gio.IOErrorEnum.TIMED_OUT, message);
        } catch (_err) {
            // 任务可能已经被完成。
        }
    }

    _streamFor(mime, msg) {
        if (mime === 'x-kde-passwordManagerHint')
            return this._memoryStream('secret');
        if (typeof msg.text === 'string' && msg.text.length > 0) {
            let text = msg.text;
            if (mime === 'x-special/gnome-copied-files' || mime === 'text/uri-list') {
                const uris = text.split(/\r?\n/).map(line => line.trim()).filter(line => line.startsWith('file://'));
                text = mime === 'x-special/gnome-copied-files'
                    ? `copy\n${uris.join('\n')}\n`
                    : `${uris.join('\n')}\n`;
            }
            return this._memoryStream(text);
        }
        if (msg.file_path) {
            const file = Gio.File.new_for_path(msg.file_path);
            return file.read(null);
        }
        if (msg.data_b64)
            return Gio.MemoryInputStream.new_from_bytes(GLib.Bytes.new(GLib.base64_decode(msg.data_b64)));
        throw new Error('empty offer');
    }

    _memoryStream(text) {
        return Gio.MemoryInputStream.new_from_bytes(new GLib.Bytes(new TextEncoder().encode(text)));
    }
});

export default class MacBridgeExtension extends Extension {
    enable() {
        this.initTranslations();
        this._text = {
            indicator: this.gettext('gnome.indicator'),
            waiting: this.gettext('gnome.waiting'),
            settings: this.gettext('gnome.settings'),
            clipboard: this.gettext('gnome.clipboard'),
            sms: this.gettext('gnome.sms'),
            calls: this.gettext('gnome.calls'),
            focus: this.gettext('gnome.focus'),
            autoCopy: this.gettext('gnome.auto_copy'),
            autoCopyTip: this.gettext('gnome.auto_copy_tip'),
            autoCopyDisabledTip: this.gettext('gnome.auto_copy_disabled_tip'),
            tipClipboard: this.gettext('gnome.tip.clipboard'),
            tipSms: this.gettext('gnome.tip.sms'),
            tipCalls: this.gettext('gnome.tip.calls'),
            focusTip: this.gettext('gnome.focus_tip'),
            masterOffSuffix: this.gettext('gnome.master_off_suffix'),
            masterOffTip: this.gettext('gnome.master_off_tip'),
            daemonDown: this.gettext('gnome.daemon_down'),
            connected: this.gettext('gnome.connected'),
            waitingPeer: this.gettext('gnome.waiting_peer'),
            reconnecting: this.gettext('gnome.reconnecting'),
            routeLan: this.gettext('gnome.route_lan'),
            routeRelay: this.gettext('gnome.route_relay'),
            history: this.gettext('gnome.history'),
            historyLoading: this.gettext('gnome.history_loading'),
            historyEmpty: this.gettext('gnome.history_empty'),
            historyClear: this.gettext('gnome.history_clear'),
            historyOffline: this.gettext('gnome.history_offline'),
            historyTimeout: this.gettext('gnome.history_timeout'),
            historyFailed: this.gettext('gnome.history_failed'),
            historyPin: this.gettext('gnome.history_pin'),
            historyDelete: this.gettext('gnome.history_delete'),
        };
        this._destroyed = false;
        this._conn = null;
        this._dataIn = null;
        this._out = null;
        this._cancellable = null;
        this._reconnectSourceId = 0;
        this._suppressUntilUs = 0;
        this._status = {connected: false, peerOnline: false, transport: 'relay'};
        this._local = {
            sync_clipboard: true,
            sync_sms: true,
            sync_calls: true,
            sync_focus: true,
            auto_copy_otp: false,
        };
        this._master = {
            known: false,
            clipboard: true,
            sms: true,
            calls: true,
            focus: true,
        };
        this._maxClipBytes = MAX_CLIPBOARD_BYTES;
        this._lanMaxClipBytes = 200 * 1024 * 1024;
        this._kinds = {text: true, rtf: true, image: true, files: true};
        this._historyEnabled = false;
        this._historyPending = null;
        this._historyMenuOpen = false;
        this._suppressHistoryActivate = false;
        this._clipSource = null;
        this._lazySource = null;
        this._updating = false;
        this._tips = new Map();

        this._clipboard = St.Clipboard.get_default();
        this._selection = global.display.get_selection();
        this._selectionSignalId = this._selection.connect(
            'owner-changed',
            this._onSelectionOwnerChanged.bind(this)
        );

        this._buildIndicator();
        this._connectSocket();
    }

    disable() {
        this._destroyed = true;

        if (this._selectionSignalId && this._selection) {
            this._selection.disconnect(this._selectionSignalId);
            this._selectionSignalId = 0;
        }
        this._selection = null;
        this._clipboard = null;

        this._clearReconnectTimer();
        this._closeConnection();

        if (this._lazySource) {
            this._lazySource.cancelAll();
            this._lazySource = null;
        }
        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }

    _buildIndicator() {
        const text = this._text;
        this._indicator = new PanelMenu.Button(0.0, text.indicator, false);
        const iconFile = Gio.File.new_for_path(GLib.build_filenamev([
            this.path, 'icons', 'macbridge-symbolic.svg',
        ]));
        this._icon = new St.Icon({
            gicon: Gio.FileIcon.new(iconFile),
            style_class: 'system-status-icon',
            icon_size: 16,
        });
        this._indicator.add_child(this._icon);

        this._statusItem = new PopupMenu.PopupMenuItem(text.waiting, {
            reactive: false,
        });
        this._statusItem.reactive = true;
        this._bindTip(this._statusItem, '');
        this._indicator.menu.addMenuItem(this._statusItem);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._clipItem = this._addSwitch(text.clipboard, 'sync_clipboard', text.tipClipboard, 'clipboard');
        this._smsItem = this._addSwitch(text.sms, 'sync_sms', text.tipSms, 'sms');
        this._callsItem = this._addSwitch(text.calls, 'sync_calls', text.tipCalls, 'calls');
        this._focusItem = this._addSwitch(text.focus, 'sync_focus', text.focusTip, 'focus');
        this._autoItem = this._addSwitch(text.autoCopy, 'auto_copy_otp', text.autoCopyTip, null);

        this._hintItem = new PopupMenu.PopupMenuItem('', {reactive: false});
        this._hintItem.visible = false;
        this._hintItem.add_style_class_name('macbridge-hint');
        // 提示按固定宽度换行。自然宽度跟着文案走时，菜单会在悬停时变宽变窄。
        const hintText = this._hintItem.label.clutter_text;
        hintText.line_wrap = true;
        hintText.line_wrap_mode = Pango.WrapMode.WORD_CHAR;
        hintText.ellipsize = Pango.EllipsizeMode.NONE;
        hintText.width = 248;
        const menuBox = this._indicator.menu.box;
        if (menuBox)
            menuBox.add_style_class_name('macbridge-menu');
        this._indicator.menu.addMenuItem(this._hintItem);

        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._historyItem = new PopupMenu.PopupSubMenuMenuItem(text.history, false);
        this._historyItem.visible = false;
        if (this._historyItem.menu.box)
            this._historyItem.menu.box.add_style_class_name('macbridge-history-menu');
        this._historyItem.menu.connect('open-state-changed', (_menu, open) => {
            this._historyMenuOpen = open;
            if (open)
                this._requestHistory();
        });
        this._indicator.menu.addMenuItem(this._historyItem);

        const settingsItem = new PopupMenu.PopupMenuItem(text.settings);
        settingsItem.connect('activate', () => this.openPreferences());
        this._indicator.menu.addMenuItem(settingsItem);

        Main.panel.addToStatusArea(this.uuid, this._indicator);
        this._refreshUI();
    }

    _bindTip(item, initialTip) {
        this._tips.set(item, initialTip);
        item.track_hover = true;
        item.connect('notify::hover', () => {
            if (!this._hintItem)
                return;
            const tip = this._tips.get(item) || '';
            if (item.hover && tip) {
                this._hintItem.label.text = tip;
                this._hintItem.visible = true;
            } else if (!item.hover && this._hintItem.label.text === tip) {
                this._hintItem.visible = false;
            }
        });
    }

    _setTip(item, tip) {
        const prev = this._tips.get(item);
        this._tips.set(item, tip);
        if (item.hover && this._hintItem && prev !== tip) {
            this._hintItem.label.text = tip;
            this._hintItem.visible = Boolean(tip);
        }
    }

    _addSwitch(baseLabel, key, baseTip, masterKey) {
        const item = new PopupMenu.PopupSwitchMenuItem(baseLabel, Boolean(this._local[key]));
        item._baseLabel = baseLabel;
        item._baseTip = baseTip;
        item._key = key;
        item._masterKey = masterKey;
        item._locked = false;
        this._bindTip(item, baseTip);
        item.connect('toggled', () => {
            if (this._updating)
                return;
            // 主端关闭或前置开关关闭时保留本机偏好，不允许误切。
            if (item._locked) {
                this._updating = true;
                item.setToggleState(Boolean(this._local[key]));
                this._updating = false;
                return;
            }
            this._local[key] = item.state;
            this._sendJSON({type: 'config_update', [key]: item.state});
            this._refreshSwitches();
        });
        this._indicator.menu.addMenuItem(item);
        return item;
    }

    _macOnline() {
        return Boolean(this._conn && this._status.connected && this._status.peerOnline && this._master.known);
    }

    _refreshSwitches() {
        const text = this._text;
        const online = this._macOnline();
        this._updating = true;

        const syncItems = [this._clipItem, this._smsItem, this._callsItem, this._focusItem];
        for (const item of syncItems) {
            if (!item)
                continue;
            const masterOff = online && !this._master[item._masterKey];
            item._locked = masterOff;
            item.setToggleState(Boolean(this._local[item._key]));
            item.label.text = masterOff ? `${item._baseLabel}${text.masterOffSuffix}` : item._baseLabel;
            if (masterOff) {
                item.add_style_class_name('macbridge-dim');
                this._setTip(item, text.masterOffTip);
            } else {
                item.remove_style_class_name('macbridge-dim');
                this._setTip(item, item._baseTip);
            }
        }

        if (this._autoItem) {
            const smsActive = Boolean(this._local.sync_sms) && !(online && !this._master.sms);
            this._autoItem._locked = !smsActive;
            this._autoItem.setToggleState(Boolean(this._local.auto_copy_otp));
            if (!smsActive) {
                this._autoItem.add_style_class_name('macbridge-dim');
                this._setTip(this._autoItem, text.autoCopyDisabledTip);
            } else {
                this._autoItem.remove_style_class_name('macbridge-dim');
                this._setTip(this._autoItem, text.autoCopyTip);
            }
        }

        this._updating = false;
    }

    _clipLimit() {
        const relay = this._maxClipBytes || MAX_CLIPBOARD_BYTES;
        if (this._status.transport === 'lan')
            return Math.max(relay, this._lanMaxClipBytes || (200 * 1024 * 1024));
        return relay;
    }

    _refreshUI() {
        if (!this._statusItem || !this._icon)
            return;
        const text = this._text;

        if (!this._conn) {
            this._statusItem.label.text = text.daemonDown;
            this._icon.opacity = 110;
            this._setTip(this._statusItem, '');
        } else if (this._status.connected && this._status.peerOnline) {
            this._statusItem.label.text = text.connected;
            this._icon.opacity = 255;
            const route = this._status.transport === 'lan' ? text.routeLan : text.routeRelay;
            this._setTip(this._statusItem, route);
        } else if (this._status.connected) {
            this._statusItem.label.text = text.waitingPeer;
            this._icon.opacity = 180;
            this._setTip(this._statusItem, '');
        } else {
            this._statusItem.label.text = text.reconnecting;
            this._icon.opacity = 130;
            this._setTip(this._statusItem, '');
        }
        this._refreshSwitches();
    }

    _socketPath() {
        return GLib.build_filenamev([GLib.get_user_runtime_dir(), 'macbridge-clip.sock']);
    }

    _connectSocket() {
        if (this._destroyed || this._conn)
            return;

        const sockPath = this._socketPath();
        const address = Gio.UnixSocketAddress.new(sockPath);
        const client = new Gio.SocketClient();
        this._cancellable = new Gio.Cancellable();

        client.connect_async(address, this._cancellable, (src, res) => {
            if (this._destroyed)
                return;
            try {
                const conn = src.connect_finish(res);
                this._conn = conn;
                this._out = conn.get_output_stream();
                this._dataIn = new Gio.DataInputStream({
                    base_stream: conn.get_input_stream(),
                    close_base_stream: false,
                });
                this._refreshUI();
                this._readNextLine();
                this._sendJSON({type: 'control', action: 'get_config'});
            } catch (_err) {
                this._scheduleReconnect();
            }
        });
    }

    _readNextLine() {
        if (this._destroyed || !this._dataIn)
            return;

        this._dataIn.read_line_async(
            GLib.PRIORITY_DEFAULT,
            this._cancellable,
            (stream, res) => {
                if (this._destroyed)
                    return;
                try {
                    const [lineBytes] = stream.read_line_finish_utf8(res);
                    if (lineBytes === null) {
                        this._handleDisconnect();
                        return;
                    }
                    if (lineBytes.length > 0)
                        this._handleDaemonMessage(lineBytes);
                    this._readNextLine();
                } catch (_err) {
                    this._handleDisconnect();
                }
            }
        );
    }

    _handleDaemonMessage(line) {
        let msg;
        try {
            msg = JSON.parse(line);
        } catch (_err) {
            return;
        }

        if (msg.type === 'status') {
            this._status = {
                connected: Boolean(msg.connected),
                peerOnline: Boolean(msg.peer_online),
                transport: msg.transport === 'lan' ? 'lan' : 'relay',
            };
            this._refreshUI();
            return;
        }

        if (msg.type === 'config') {
            if (typeof msg.sync_clipboard === 'boolean')
                this._local.sync_clipboard = msg.sync_clipboard;
            if (typeof msg.sync_sms === 'boolean')
                this._local.sync_sms = msg.sync_sms;
            if (typeof msg.sync_calls === 'boolean')
                this._local.sync_calls = msg.sync_calls;
            if (typeof msg.sync_focus === 'boolean')
                this._local.sync_focus = msg.sync_focus;
            if (typeof msg.auto_copy_otp === 'boolean')
                this._local.auto_copy_otp = msg.auto_copy_otp;

            if (msg.settings) {
                this._master = {
                    known: true,
                    clipboard: Boolean(msg.settings.enable_clipboard),
                    sms: Boolean(msg.settings.enable_sms),
                    calls: Boolean(msg.settings.enable_calls),
                    focus: msg.settings.enable_focus !== false,
                };
                if (msg.settings.max_clip_bytes > 0)
                    this._maxClipBytes = msg.settings.max_clip_bytes;
                if (msg.settings.lan_max_clip_bytes > 0)
                    this._lanMaxClipBytes = msg.settings.lan_max_clip_bytes;
                this._kinds = {
                    text: msg.settings.clip_text !== false,
                    rtf: msg.settings.clip_rtf !== false,
                    image: msg.settings.clip_image !== false,
                    files: msg.settings.clip_files !== false,
                };
                this._historyEnabled = msg.settings.history_enabled === true;
                if (this._historyItem)
                    this._historyItem.visible = this._historyEnabled;
            }
            this._refreshSwitches();
            return;
        }

        if (msg.type === 'set_clip' && this._clipboard) {
            // 抑制接下来 500ms 内自身写入触发的 owner-changed 事件
            this._suppressUntilUs = GLib.get_monotonic_time() + 500000;
            this._clearLazy();
            this._applyRemoteClip(msg);
            return;
        }
        if (msg.type === 'set_clip_offer' && msg.offer) {
            this._installLazyOffer(msg.offer);
            return;
        }
        if (msg.type === 'offer_ready' && this._lazySource)
            this._lazySource.complete(msg);
        if (msg.type === 'history_list_resp') {
            this._showHistoryList(msg);
            return;
        }
        if (msg.type === 'history_action_resp') {
            const pending = this._historyPending;
            this._historyPending = null;
            if (!this._historyItem || !this._historyMenuOpen)
                return;
            if (msg.ok && pending !== 'paste')
                this._requestHistory();
            else if (!msg.ok)
                this._showHistoryMessage(this._historyErrorText(msg.error));
        }
    }

    _installLazyOffer(offer) {
        this._suppressUntilUs = GLib.get_monotonic_time() + 500000;
        this._clearLazy();
        if (!this._selection || !offer)
            return;
        try {
            const source = new MacBridgeLazySource(offer, (offerId, mime) => {
                this._sendJSON({type: 'pull_offer', offer_id: offerId, mime});
            });
            this._lazySource = source;
            this._selection.set_owner(Meta.SelectionType.SELECTION_CLIPBOARD, source);
        } catch (_err) {
            this._lazySource = null;
        }
    }

    _clearLazy() {
        if (!this._lazySource)
            return;
        this._lazySource.cancelAll();
        this._lazySource = null;
    }

    _applyRemoteClip(msg) {
        const mime = msg.mime || 'text/plain;charset=utf-8';
        let raw = null;
        if (msg.file_path)
            raw = this._readIPCFile(msg.file_path);
        if (mime === 'text/uri-list') {
            const text = msg.text || (raw ? new TextDecoder().decode(raw) : '');
            if (text)
                this._offerFiles(text);
            return;
        }
        if (mime === 'text/html') {
            const html = msg.text || (raw ? new TextDecoder().decode(raw) : '');
            if (html)
                this._offerRich(html, msg.text_fallback || '');
            return;
        }
        if (mime.startsWith('text/')) {
            const text = msg.text || (raw ? new TextDecoder().decode(raw) : '');
            if (text)
                this._clipboard.set_text(St.ClipboardType.CLIPBOARD, text);
            return;
        }
        if (!raw && msg.data_b64)
            raw = GLib.base64_decode(msg.data_b64);
        if (raw && raw.length > 0 && raw.length <= this._clipLimit()) {
            this._clipboard.set_content(St.ClipboardType.CLIPBOARD, mime, new GLib.Bytes(raw));
        }
    }

    _offerFiles(uriText) {
        const uris = uriText.split(/\r?\n/).map(line => line.trim()).filter(line => line.startsWith('file://'));
        if (uris.length === 0)
            return;
        const enc = new TextEncoder();
        // 第一种是 GNOME 文件管理器要的格式，多 MIME 失败时至少文件粘贴还在。
        this._offerMultiple([
            {mime: 'x-special/gnome-copied-files', bytes: enc.encode(`copy\n${uris.join('\n')}\n`)},
            {mime: 'text/uri-list', bytes: enc.encode(`${uris.join('\n')}\n`)},
        ]);
    }

    _offerRich(html, plain) {
        const enc = new TextEncoder();
        const entries = [{mime: 'text/html', bytes: enc.encode(html)}];
        if (plain)
            entries.push({mime: 'text/plain;charset=utf-8', bytes: enc.encode(plain)});
        this._offerMultiple(entries);
    }

    _offerMultiple(entries) {
        const prepared = entries
            .filter(entry => entry.bytes && entry.bytes.length > 0)
            .map(entry => ({
                mime: entry.mime,
                bytes: entry.bytes instanceof GLib.Bytes ? entry.bytes : new GLib.Bytes(entry.bytes),
            }));
        if (prepared.length === 0)
            return;
        if (prepared.length === 1 || !this._selection) {
            this._offerSingle(prepared[0]);
            return;
        }
        try {
            const source = new MacBridgeClipSource(prepared);
            this._clipSource = source;
            this._selection.set_owner(Meta.SelectionType.SELECTION_CLIPBOARD, source);
            const offered = this._clipboard.get_mimetypes(St.ClipboardType.CLIPBOARD) || [];
            if (!prepared.every(entry => offered.includes(entry.mime)))
                this._offerSingle(prepared[0]);
        } catch (_err) {
            this._offerSingle(prepared[0]);
        }
    }

    _offerSingle(entry) {
        const bytes = entry.bytes instanceof GLib.Bytes ? entry.bytes : new GLib.Bytes(entry.bytes);
        if (entry.mime.startsWith('text/plain')) {
            const raw = bytes.get_data ? bytes.get_data() : bytes;
            this._clipboard.set_text(St.ClipboardType.CLIPBOARD, new TextDecoder().decode(raw));
            return;
        }
        this._clipboard.set_content(St.ClipboardType.CLIPBOARD, entry.mime, bytes);
    }

    _ipcDir() {
        const runtime = GLib.get_user_runtime_dir() || '/tmp';
        return GLib.build_filenamev([runtime, 'macbridge-ipc']);
    }

    _writeIPCFile(bytes) {
        const dir = this._ipcDir();
        GLib.mkdir_with_parents(dir, 0o700);
        const path = GLib.build_filenamev([dir, GLib.uuid_string_random()]);
        const file = Gio.File.new_for_path(path);
        file.replace_contents(bytes, null, false, Gio.FileCreateFlags.PRIVATE, null);
        return path;
    }

    _readIPCFile(path) {
        const dir = this._ipcDir();
        if (!path || !path.startsWith(`${dir}/`))
            return null;
        try {
            const file = Gio.File.new_for_path(path);
            const [, contents] = file.load_contents(null);
            try {
                file.delete(null);
            } catch (_err) {}
            return contents;
        } catch (_err) {
            return null;
        }
    }

    _sendClip(obj) {
        const msg = {...obj};
        if (typeof msg.text === 'string') {
            const bytes = new TextEncoder().encode(msg.text);
            if (bytes.length > IPC_SPILL) {
                msg.file_path = this._writeIPCFile(bytes);
                delete msg.text;
            }
        } else if (msg.data_b64) {
            const raw = GLib.base64_decode(msg.data_b64);
            if (raw && raw.length > IPC_SPILL) {
                msg.file_path = this._writeIPCFile(raw);
                delete msg.data_b64;
            }
        }
        this._sendJSON(msg);
    }

    _onSelectionOwnerChanged(_selection, selectionType) {
        if (this._destroyed || !this._conn)
            return;
        if (!this._local.sync_clipboard || (this._master.known && !this._master.clipboard))
            return;
        if (selectionType !== Meta.SelectionType.SELECTION_CLIPBOARD)
            return;
        if (GLib.get_monotonic_time() < this._suppressUntilUs)
            return;

        const mimes = this._clipboard.get_mimetypes(St.ClipboardType.CLIPBOARD) || [];
        const has = mime => mimes.includes(mime);
        const kinds = this._kinds || {text: true, rtf: true, image: true, files: true};
        const hasText = mimes.some(m =>
            m === 'text/plain;charset=utf-8' || m === 'text/plain' || m === 'UTF8_STRING'
        );

        if (kinds.files && (has('text/uri-list') || has('x-special/gnome-copied-files'))) {
            const mime = has('text/uri-list') ? 'text/uri-list' : 'x-special/gnome-copied-files';
            this._clipboard.get_content(St.ClipboardType.CLIPBOARD, mime, (_cb, bytes) => {
                if (this._destroyed || !bytes)
                    return;
                const text = new TextDecoder().decode(bytes.get_data());
                if (!text)
                    return;
                this._sendClip({type: 'clip_changed', mime, text});
            });
            return;
        }

        const imageMime = mimes.find(m => m === 'image/png' || m === 'image/jpeg' || m === 'image/tiff');
        if (kinds.image && imageMime) {
            this._clipboard.get_content(St.ClipboardType.CLIPBOARD, imageMime, (_cb, bytes) => {
                if (this._destroyed || !bytes)
                    return;
                const raw = bytes.get_data();
                if (!raw || raw.length === 0 || raw.length > this._clipLimit())
                    return;
                this._sendClip({
                    type: 'clip_changed',
                    mime: imageMime,
                    data_b64: GLib.base64_encode(raw),
                });
            });
            return;
        }

        if (kinds.rtf && has('text/html')) {
            this._clipboard.get_content(St.ClipboardType.CLIPBOARD, 'text/html', (_cb, bytes) => {
                if (this._destroyed || !bytes)
                    return;
                const html = new TextDecoder().decode(bytes.get_data());
                if (!html)
                    return;
                this._clipboard.get_text(St.ClipboardType.CLIPBOARD, (_cb2, plain) => {
                    if (this._destroyed)
                        return;
                    this._sendClip({
                        type: 'clip_changed',
                        mime: 'text/html',
                        text: html,
                        text_fallback: plain || '',
                    });
                });
            });
            return;
        }

        if (kinds.text && hasText) {
            this._clipboard.get_text(St.ClipboardType.CLIPBOARD, (_cb, text) => {
                if (this._destroyed || !text || text.length === 0)
                    return;
                this._sendClip({
                    type: 'clip_changed',
                    mime: 'text/plain;charset=utf-8',
                    text,
                });
            });
        }
    }

    _sendJSON(obj) {
        if (!this._out || this._destroyed)
            return;
        try {
            const bytes = new TextEncoder().encode(`${JSON.stringify(obj)}\n`);
            this._out.write_bytes_async(
                new GLib.Bytes(bytes),
                GLib.PRIORITY_DEFAULT,
                this._cancellable,
                (stream, res) => {
                    try {
                        stream.write_bytes_finish(res);
                    } catch (_err) {
                        this._handleDisconnect();
                    }
                }
            );
        } catch (_err) {
            this._handleDisconnect();
        }
    }

    _handleDisconnect() {
        this._closeConnection();
        this._refreshUI();
        if (!this._destroyed)
            this._scheduleReconnect();
    }

    _closeConnection() {
        if (this._cancellable) {
            this._cancellable.cancel();
            this._cancellable = null;
        }
        if (this._conn) {
            try {
                this._conn.close(null);
            } catch (_err) {
                // 忽略关闭过程中的重复错误
            }
            this._conn = null;
        }
        this._dataIn = null;
        this._out = null;
    }

    _scheduleReconnect() {
        if (this._destroyed || this._reconnectSourceId)
            return;
        this._reconnectSourceId = GLib.timeout_add_seconds(
            GLib.PRIORITY_DEFAULT,
            RECONNECT_DELAY_SEC,
            () => {
                this._reconnectSourceId = 0;
                this._connectSocket();
                return GLib.SOURCE_REMOVE;
            }
        );
    }

    _requestHistory() {
        if (!this._historyItem)
            return;
        const menu = this._historyItem.menu;
        menu.removeAll();
        const loading = new PopupMenu.PopupMenuItem(this._text.historyLoading, {reactive: false});
        this._fitHistoryLabel(loading);
        menu.addMenuItem(loading);
        this._historyPending = 'list';
        this._sendJSON({type: 'history_list', limit: 20});
    }

    _showHistoryList(msg) {
        if (!this._historyItem || !this._historyMenuOpen)
            return;
        if (msg.error) {
            this._showHistoryMessage(this._historyErrorText(msg.error));
            return;
        }
        const items = Array.isArray(msg.items) ? msg.items : [];
        const menu = this._historyItem.menu;
        menu.removeAll();
        if (items.length === 0) {
            const empty = new PopupMenu.PopupMenuItem(this._text.historyEmpty, {reactive: false});
            this._fitHistoryLabel(empty);
            menu.addMenuItem(empty);
        } else {
            for (const entry of items)
                menu.addMenuItem(this._historyRow(entry));
        }
        menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());
        const clear = new PopupMenu.PopupMenuItem(this._text.historyClear);
        this._fitHistoryLabel(clear);
        clear.connect('activate', () => {
            this._historyPending = 'clear';
            this._sendJSON({type: 'history_action', action: 'clear'});
        });
        menu.addMenuItem(clear);
    }

    _showHistoryMessage(text) {
        if (!this._historyItem)
            return;
        const menu = this._historyItem.menu;
        menu.removeAll();
        const item = new PopupMenu.PopupMenuItem(text, {reactive: false});
        this._fitHistoryLabel(item);
        menu.addMenuItem(item);
    }

    _historyErrorText(error) {
        if (error === 'mac_offline')
            return this._text.historyOffline;
        if (error === 'timeout')
            return this._text.historyTimeout;
        return this._text.historyFailed;
    }

    _historyRow(entry) {
        const preview = String(entry.preview || entry.kind || '').replace(/\s+/g, ' ').trim();
        const label = entry.pinned ? `★ ${preview}` : preview;
        const item = new PopupMenu.PopupMenuItem(label || this._text.historyEmpty);
        this._fitHistoryLabel(item);
        item.connect('activate', () => {
            if (this._suppressHistoryActivate) {
                this._suppressHistoryActivate = false;
                return;
            }
            this._historyPending = 'paste';
            this._sendJSON({type: 'history_action', action: 'paste', id: entry.id});
            this._indicator.menu.close();
        });
        const pin = new St.Button({
            style_class: 'macbridge-history-btn',
            child: new St.Icon({
                icon_name: entry.pinned ? 'starred-symbolic' : 'non-starred-symbolic',
                icon_size: 14,
            }),
            can_focus: true,
            accessible_name: this._text.historyPin,
        });
        this._bindHistoryButton(pin, () => {
            this._historyPending = entry.pinned ? 'unpin' : 'pin';
            this._sendJSON({
                type: 'history_action',
                action: entry.pinned ? 'unpin' : 'pin',
                id: entry.id,
            });
        });
        item.add_child(pin);
        const del = new St.Button({
            style_class: 'macbridge-history-btn',
            child: new St.Icon({icon_name: 'edit-delete-symbolic', icon_size: 14}),
            can_focus: true,
            accessible_name: this._text.historyDelete,
        });
        this._bindHistoryButton(del, () => {
            this._historyPending = 'delete';
            this._sendJSON({type: 'history_action', action: 'delete', id: entry.id});
        });
        item.add_child(del);
        return item;
    }

    _fitHistoryLabel(item) {
        item.add_style_class_name('macbridge-history-row');
        if (!item.label)
            return;
        item.label.add_style_class_name('macbridge-history-label');
        item.label.x_expand = false;
        const clutter = item.label.clutter_text;
        clutter.ellipsize = Pango.EllipsizeMode.END;
        clutter.line_wrap = false;
        clutter.single_line_mode = true;
        clutter.width = 168;
    }

    _bindHistoryButton(actor, action) {
        let ran = false;
        const run = () => {
            if (ran)
                return;
            ran = true;
            this._suppressHistoryActivate = true;
            action();
        };
        actor.connect('clicked', run);
        actor.connect('button-press-event', () => {
            this._suppressHistoryActivate = true;
            return Clutter.EVENT_STOP;
        });
        actor.connect('button-release-event', () => {
            run();
            return Clutter.EVENT_STOP;
        });
    }

    _clearReconnectTimer() {
        if (this._reconnectSourceId) {
            GLib.source_remove(this._reconnectSourceId);
            this._reconnectSourceId = 0;
        }
    }
}
