import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Meta from 'gi://Meta';
import Pango from 'gi://Pango';
import St from 'gi://St';

import {Extension} from 'resource:///org/gnome/shell/extensions/extension.js';
import * as Main from 'resource:///org/gnome/shell/ui/main.js';
import * as PanelMenu from 'resource:///org/gnome/shell/ui/panelMenu.js';
import * as PopupMenu from 'resource:///org/gnome/shell/ui/popupMenu.js';

const MAX_CLIPBOARD_BYTES = 10 * 1024 * 1024;
const RECONNECT_DELAY_SEC = 3;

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
        };
        this._destroyed = false;
        this._conn = null;
        this._dataIn = null;
        this._out = null;
        this._cancellable = null;
        this._reconnectSourceId = 0;
        this._suppressUntilUs = 0;
        this._status = {connected: false, peerOnline: false};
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
        return this._maxClipBytes || MAX_CLIPBOARD_BYTES;
    }

    _refreshUI() {
        if (!this._statusItem || !this._icon)
            return;
        const text = this._text;

        if (!this._conn) {
            this._statusItem.label.text = text.daemonDown;
            this._icon.opacity = 110;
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
            }
            this._refreshSwitches();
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
        if (this._destroyed || !this._conn)
            return;
        if (!this._local.sync_clipboard || (this._master.known && !this._master.clipboard))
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

    _clearReconnectTimer() {
        if (this._reconnectSourceId) {
            GLib.source_remove(this._reconnectSourceId);
            this._reconnectSourceId = 0;
        }
    }
}
