import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const MAX_CLIPBOARD_BYTES = 10 * 1024 * 1024;
const RECONNECT_DELAY_SEC = 3;

const UI_TEXT = {
    en: {
        indicator: 'MacBridge',
        waiting: 'MacBridge: waiting for daemon...',
        pause: 'Pause clipboard sync',
        settings: 'OTP rules…',
        clipboard: 'Sync clipboard',
        sms: 'Sync SMS',
        calls: 'Sync calls',
        autoCopy: 'Auto-copy OTP',
        daemonDown: 'Daemon not connected',
        paused: 'Sync paused',
        connected: 'Connected to MacBook (E2EE)',
        waitingPeer: 'Relay connected · waiting for MacBook',
        reconnecting: 'Reconnecting to relay...',
    },
    zh: {
        indicator: 'MacBridge',
        waiting: 'MacBridge：等待守护进程...',
        pause: '暂停剪贴板同步',
        settings: '验证码规则…',
        clipboard: '同步剪贴板',
        sms: '同步短信',
        calls: '同步来电',
        autoCopy: '自动复制验证码',
        daemonDown: '守护进程未连接',
        paused: '同步已暂停',
        connected: '已连接 MacBook (E2EE)',
        waitingPeer: '已连中继 · 等待 MacBook 在线',
        reconnecting: '正在重连中继服务器...',
    },
};

function prefersChinese() {
    let names = [];
    try {
        names = GLib.get_language_names() || [];
    } catch (_err) {
        return false;
    }
    for (let i = 0; i < names.length; i++) {
        const name = String(names[i] ?? '').toLowerCase();
        if (name.includes('zh'))
            return true;
    }
    return false;
}

function uiText() {
    return prefersChinese() ? UI_TEXT.zh : UI_TEXT.en;
}

export default class MacBridgeExtension extends Extension {
    enable() {
        this._destroyed = false;
        this._conn = null;
        this._dataIn = null;
        this._out = null;
        this._cancellable = null;
        this._reconnectSourceId = 0;
        this._suppressUntilUs = 0;
        this._status = {connected: false, peerOnline: false, paused: false};
        this._settings = null;
        this._updating = false;
        this._text = uiText();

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

        if (this._indicator) {
            this._indicator.destroy();
            this._indicator = null;
        }
    }

    _buildIndicator() {
        const text = this._text;
        this._indicator = new PanelMenu.Button(0.0, text.indicator, false);
        this._icon = new St.Icon({
            icon_name: 'phone-symbolic',
            style_class: 'system-status-icon',
        });
        this._indicator.add_child(this._icon);

        this._statusItem = new PopupMenu.PopupMenuItem(text.waiting, {
            reactive: false,
        });
        this._indicator.menu.addMenuItem(this._statusItem);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._pauseItem = new PopupMenu.PopupSwitchMenuItem(text.pause, false);
        this._pauseItem.connect('toggled', () => {
            if (this._updating)
                return;
            this._sendJSON({type: 'control', action: 'toggle_pause'});
        });
        this._indicator.menu.addMenuItem(this._pauseItem);
        this._indicator.menu.addMenuItem(new PopupMenu.PopupSeparatorMenuItem());

        this._clipItem = this._addSwitch(text.clipboard, 'enable_clipboard');
        this._smsItem = this._addSwitch(text.sms, 'enable_sms');
        this._callsItem = this._addSwitch(text.calls, 'enable_calls');
        this._autoItem = this._addSwitch(text.autoCopy, 'auto_copy_otp');

        const settingsItem = new PopupMenu.PopupMenuItem(text.settings);
        settingsItem.connect('activate', () => this.openPreferences());
        this._indicator.menu.addMenuItem(settingsItem);

        Main.panel.addToStatusArea(this.uuid, this._indicator);
        this._refreshUI();
    }

    _addSwitch(label, key) {
        const item = new PopupMenu.PopupSwitchMenuItem(label, false);
        const shared = key !== 'auto_copy_otp';
        // 收到守护进程的 config 之前，开关不能改共享设置，否则界面和实际状态会脱节。
        if (shared)
            item.reactive = false;
        item.connect('toggled', () => {
            if (this._updating)
                return;
            if (shared && !this._settings) {
                this._updating = true;
                item.setToggleState(!item.state);
                this._updating = false;
                return;
            }
            if (key === 'auto_copy_otp') {
                this._sendJSON({type: 'config_update', auto_copy_otp: item.state});
                return;
            }
            const settings = Object.assign({}, this._settings);
            settings[key] = item.state;
            this._settings = settings;
            this._sendJSON({type: 'config_update', settings});
        });
        this._indicator.menu.addMenuItem(item);
        return item;
    }

    _clipLimit() {
        return this._settings?.max_clip_bytes || MAX_CLIPBOARD_BYTES;
    }

    _refreshUI() {
        if (!this._statusItem || !this._icon)
            return;
        const text = this._text;

        if (!this._conn) {
            this._statusItem.label.text = text.daemonDown;
            this._icon.opacity = 110;
            return;
        }
        if (this._status.paused) {
            this._statusItem.label.text = text.paused;
            this._icon.opacity = 140;
        } else if (this._status.connected && this._status.peerOnline) {
            this._statusItem.label.text = text.connected;
            this._icon.opacity = 255;
        } else if (this._status.connected) {
            this._statusItem.label.text = text.waitingPeer;
            this._icon.opacity = 180;
        } else {
            this._statusItem.label.text = text.reconnecting;
            this._icon.opacity = 130;
        }
        this._pauseItem.setToggleState(Boolean(this._status.paused));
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
                paused: Boolean(msg.paused),
            };
            this._refreshUI();
            return;
        }

        if (msg.type === 'config' && msg.settings) {
            this._settings = msg.settings;
            this._updating = true;
            this._clipItem?.setToggleState(Boolean(msg.settings.enable_clipboard));
            this._smsItem?.setToggleState(Boolean(msg.settings.enable_sms));
            this._callsItem?.setToggleState(Boolean(msg.settings.enable_calls));
            this._autoItem?.setToggleState(Boolean(msg.auto_copy_otp));
            if (this._clipItem)
                this._clipItem.reactive = true;
            if (this._smsItem)
                this._smsItem.reactive = true;
            if (this._callsItem)
                this._callsItem.reactive = true;
            this._updating = false;
            return;
        }

        if (msg.type === 'set_clip' && this._clipboard) {
            // 抑制接下来 500ms 内自身写入触发的 owner-changed 事件
            this._suppressUntilUs = GLib.get_monotonic_time() + 500000;
            const mime = msg.mime || 'text/plain;charset=utf-8';
            if (mime.startsWith('text/')) {
                const text = msg.text ?? '';
                if (text.length > 0)
                    this._clipboard.set_text(St.ClipboardType.CLIPBOARD, text);
            } else if (msg.data_b64) {
                const raw = GLib.base64_decode(msg.data_b64);
                if (raw && raw.length > 0 && raw.length <= this._clipLimit()) {
                    this._clipboard.set_content(
                        St.ClipboardType.CLIPBOARD,
                        mime,
                        new GLib.Bytes(raw)
                    );
                }
            }
        }
    }

    _onSelectionOwnerChanged(_selection, selectionType) {
        if (this._destroyed || !this._conn || this._status.paused)
            return;
        if (selectionType !== Meta.SelectionType.SELECTION_CLIPBOARD)
            return;
        if (GLib.get_monotonic_time() < this._suppressUntilUs)
            return;

        const mimes = this._clipboard.get_mimetypes(St.ClipboardType.CLIPBOARD) || [];
        const hasText = mimes.some(m =>
            m === 'text/plain;charset=utf-8' || m === 'text/plain' || m === 'UTF8_STRING'
        );
        const imageMime = mimes.find(m => m === 'image/png' || m === 'image/jpeg');

        if (hasText) {
            this._clipboard.get_text(St.ClipboardType.CLIPBOARD, (_cb, text) => {
                if (this._destroyed || !text || text.length === 0)
                    return;
                this._sendJSON({
                    type: 'clip_changed',
                    mime: 'text/plain;charset=utf-8',
                    text,
                });
            });
            return;
        }

        if (imageMime) {
            this._clipboard.get_content(St.ClipboardType.CLIPBOARD, imageMime, (_cb, bytes) => {
                if (this._destroyed || !bytes)
                    return;
                const raw = bytes.get_data();
                if (!raw || raw.length === 0 || raw.length > this._clipLimit())
                    return;
                this._sendJSON({
                    type: 'clip_changed',
                    mime: imageMime,
                    data_b64: GLib.base64_encode(raw),
                });
            });
        }
    }

    _sendJSON(obj) {
        if (!this._out || this._destroyed)
            return;
        try {
            const bytes = new GLib.Bytes(new TextEncoder().encode(`${JSON.stringify(obj)}\n`));
            this._out.write_bytes_async(bytes, GLib.PRIORITY_DEFAULT, this._cancellable, (s, res) => {
                try {
                    s.write_bytes_finish(res);
                } catch (_err) {
                    this._handleDisconnect();
                }
            });
        } catch (_err) {
            this._handleDisconnect();
        }
    }

    _handleDisconnect() {
        this._closeConnection();
        this._refreshUI();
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
                // 关闭已断开的本地套接字
            }
            this._conn = null;
        }
        this._dataIn = null;
        this._out = null;
    }

    _clearReconnectTimer() {
        if (this._reconnectSourceId) {
            GLib.source_remove(this._reconnectSourceId);
            this._reconnectSourceId = 0;
        }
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
}
