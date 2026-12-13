import Adw from 'gi://Adw';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Gtk from 'gi://Gtk';

import {ExtensionPreferences} from 'resource:///org/gnome/Shell/Extensions/js/extensions/prefs.js';

export default class MacBridgePreferences extends ExtensionPreferences {
    fillPreferencesWindow(window) {
        const page = new Adw.PreferencesPage();
        const group = new Adw.PreferencesGroup();
        page.add(group);
        window.add(page);

        this._relay = new Gtk.Label({wrap: true, xalign: 0});
        this._patterns = textView();
        this._keywords = textView();
        this._excluded = textView();
        this._status = new Gtk.Label({xalign: 0});

        const zh = prefersChinese();
        group.add(row(zh ? '服务器' : 'Server', this._relay));
        group.add(row(zh ? '验证码正则，一行一条' : 'OTP patterns, one per line', this._patterns));
        group.add(row(zh ? '额外关键词' : 'Extra keywords', this._keywords));
        group.add(row(zh ? '排除号码' : 'Excluded numbers', this._excluded));

        const save = new Gtk.Button({label: zh ? '保存到 Mac' : 'Save to Mac'});
        save.connect('clicked', () => this._save());
        group.add(save);
        group.add(this._status);
        this._status.label = zh ? '正在连接守护进程…' : 'Connecting to the daemon…';
        this._cancellable = new Gio.Cancellable();
        window.connect('close-request', () => {
            this._shutdown();
        });
        this._connect();
    }

    _connect() {
        const path = GLib.build_filenamev([GLib.get_user_runtime_dir(), 'macbridge-clip.sock']);
        const client = new Gio.SocketClient();
        const address = Gio.UnixSocketAddress.new(path);
        const cancellable = this._cancellable;
        client.connect_async(address, cancellable, (src, res) => {
            try {
                const conn = src.connect_finish(res);
                if (this._closing || (cancellable && cancellable.is_cancelled())) {
                    try {
                        conn.close(null);
                    } catch (_closeErr) {
                        // 窗口已经关掉
                    }
                    return;
                }
                this._conn = conn;
                this._out = conn.get_output_stream();
                this._input = new Gio.DataInputStream({base_stream: conn.get_input_stream()});
                this._read();
                this._send({type: 'control', action: 'get_config'});
            } catch (_err) {
                if (this._closing || (cancellable && cancellable.is_cancelled()))
                    return;
                this._status.label = prefersChinese()
                    ? '守护进程未连接'
                    : 'Daemon is not connected';
            }
        });
    }

    _read() {
        if (!this._input || this._closing || !this._cancellable || this._cancellable.is_cancelled())
            return;
        this._input.read_line_async(GLib.PRIORITY_DEFAULT, this._cancellable, (stream, res) => {
            try {
                const [line] = stream.read_line_finish_utf8(res);
                // EOF 时 line 为 null 且不抛错。继续读会空转。
                if (line === null) {
                    if (!this._closing && this._status)
                        this._status.label = prefersChinese() ? '连接已断开' : 'Disconnected';
                    return;
                }
                if (line)
                    this._onLine(line);
                this._read();
            } catch (_err) {
                if (this._closing || (this._cancellable && this._cancellable.is_cancelled()))
                    return;
                this._status.label = prefersChinese() ? '连接已断开' : 'Disconnected';
            }
        });
    }

    _onLine(line) {
        let msg;
        try {
            msg = JSON.parse(line);
        } catch (_err) {
            return;
        }
        if (msg.type !== 'config' || !msg.settings)
            return;
        const settings = msg.settings;
        this._settings = settings;
        this._relay.label = msg.relay_url || '';
        setText(this._patterns, (settings.otp_patterns || []).join('\n'));
        setText(this._keywords, (settings.otp_keywords || []).join('\n'));
        setText(this._excluded, (settings.otp_excluded_numbers || []).join('\n'));
        this._status.label = prefersChinese() ? '已从 Mac 读取' : 'Loaded from the Mac';
    }

    _save() {
        if (!this._settings) {
            this._status.label = prefersChinese() ? '还没有设置可保存' : 'No settings loaded yet';
            return;
        }
        const keywords = lines(getText(this._keywords));
        const settings = Object.assign({}, this._settings, {
            otp_patterns: lines(getText(this._patterns)),
            otp_keywords: keywords,
            otp_excluded_numbers: lines(getText(this._excluded)),
        });
        this._settings = settings;
        if (this._send({type: 'config_update', settings}))
            this._status.label = prefersChinese() ? '已提交，等待 Mac 确认' : 'Submitted, waiting for the Mac';
    }

    _send(obj) {
        if (!this._out) {
            if (this._status)
                this._status.label = prefersChinese() ? '发送失败' : 'Send failed';
            return false;
        }
        try {
            this._out.write_bytes(
                new GLib.Bytes(new TextEncoder().encode(`${JSON.stringify(obj)}\n`)),
                this._cancellable
            );
            return true;
        } catch (_err) {
            if (this._status)
                this._status.label = prefersChinese() ? '发送失败' : 'Send failed';
            return false;
        }
    }

    // 窗口关闭时取消未完成的套接字操作，避免连接和回调留下来。
    _shutdown() {
        this._closing = true;
        const cancellable = this._cancellable;
        this._cancellable = null;
        if (cancellable)
            cancellable.cancel();
        const input = this._input;
        const out = this._out;
        const conn = this._conn;
        this._input = null;
        this._out = null;
        this._conn = null;
        try {
            if (input)
                input.close(null);
        } catch (_err) {
            // 关闭时流可能已经结束
        }
        try {
            if (out)
                out.close(null);
        } catch (_err) {
            // 关闭时流可能已经结束
        }
        try {
            if (conn)
                conn.close(null);
        } catch (_err) {
            // 套接字可能已经断开
        }
    }
}

function prefersChinese() {
    const names = GLib.get_language_names() || [];
    return names.some(name => String(name).toLowerCase().includes('zh'));
}

function textView() {
    const view = new Gtk.TextView({monospace: true, wrap_mode: Gtk.WrapMode.WORD_CHAR});
    view.set_size_request(-1, 72);
    return view;
}

function row(title, child) {
    const box = new Gtk.Box({orientation: Gtk.Orientation.VERTICAL, spacing: 4});
    box.append(new Gtk.Label({label: title, xalign: 0}));
    if (child instanceof Gtk.TextView) {
        const scroll = new Gtk.ScrolledWindow({child, vexpand: false});
        scroll.set_min_content_height(72);
        box.append(scroll);
    } else {
        box.append(child);
    }
    return box;
}

function buffer(view) {
    return view.get_buffer();
}

function getText(view) {
    const buf = buffer(view);
    return buf.get_text(buf.get_start_iter(), buf.get_end_iter(), false);
}

function setText(view, text) {
    buffer(view).set_text(text || '', -1);
}

function lines(text) {
    return String(text || '').split('\n').map(line => line.trim()).filter(Boolean);
}
