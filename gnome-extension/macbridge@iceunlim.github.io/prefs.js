import Adw from 'gi://Adw';
import Gdk from 'gi://Gdk';
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import Gtk from 'gi://Gtk';
import Pango from 'gi://Pango';
import Soup from 'gi://Soup';

import {ExtensionPreferences} from 'resource:///org/gnome/Shell/Extensions/js/extensions/prefs.js';

export default class MacBridgePreferences extends ExtensionPreferences {
    fillPreferencesWindow(window) {
        this.initTranslations();
        this._t = key => this.gettext(key);
        this._window = window;
        window.set_title(this._t('gnome.prefs.title'));
        window.set_default_size(560, 480);
        window.set_search_enabled(false);
        installResultColors();

        const relayPage = new Adw.PreferencesPage({
            title: this._t('gnome.prefs.server'),
            icon_name: 'network-transmit-receive-symbolic',
        });
        const relayGroup = new Adw.PreferencesGroup();
        this._relay = new Adw.EntryRow({
            title: this._t('gnome.prefs.server'),
            show_apply_button: false,
        });
        const test = new Gtk.Button({
            label: this._t('gnome.prefs.test'),
            valign: Gtk.Align.CENTER,
        });
        test.connect('clicked', () => this._testRelay());
        this._testResult = new Gtk.Label({
            xalign: 1,
            width_chars: 12,
            max_width_chars: 16,
            ellipsize: Pango.EllipsizeMode.END,
            valign: Gtk.Align.CENTER,
        });
        this._relay.add_suffix(this._testResult);
        this._relay.add_suffix(test);
        relayGroup.add(this._relay);
        relayPage.add(relayGroup);
        relayPage.add(saveGroup(saveButton(this._t('gnome.prefs.save'), () => this._saveRelay())));

        const otpPage = new Adw.PreferencesPage({
            title: this._t('gnome.prefs.otp'),
            icon_name: 'dialog-password-symbolic',
        });
        this._patterns = textView();
        this._keywords = textView();
        this._excluded = textView();
        otpPage.add(editorGroup(this._t('gnome.prefs.patterns'), this._patterns, this._t('gnome.prefs.placeholder_patterns'), 96));
        otpPage.add(editorGroup(this._t('gnome.prefs.keywords'), this._keywords, this._t('gnome.prefs.placeholder_keywords'), 72));
        otpPage.add(editorGroup(this._t('gnome.prefs.excluded'), this._excluded, this._t('gnome.prefs.placeholder_excluded'), 72));
        otpPage.add(saveGroup(saveButton(this._t('gnome.prefs.save'), () => this._saveRules())));

        const updatePage = this._buildUpdatePage(window);

        window.add(relayPage);
        window.add(otpPage);
        window.add(updatePage);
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
                this._send({type: 'control', action: 'get_rules'});
            } catch (_err) {
                if (this._closing || (cancellable && cancellable.is_cancelled()))
                    return;
                this._toast(this._t('gnome.daemon_down'));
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
                    if (!this._closing)
                        this._toast(this._t('gnome.prefs.disconnected'));
                    return;
                }
                if (line)
                    this._onLine(line);
                this._read();
            } catch (_err) {
                if (this._closing || (this._cancellable && this._cancellable.is_cancelled()))
                    return;
                this._toast(this._t('gnome.prefs.disconnected'));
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
        if (msg.type === 'update_status' && msg.update) {
            this._applyUpdateStatus(msg.update);
            return;
        }
        if (msg.type === 'rules_result') {
            if (msg.rules_ok)
                this._toast(this._t('gnome.prefs.rules_saved'));
            else if (msg.rules_error === 'mac_offline')
                this._toast(this._t('gnome.prefs.mac_offline'));
            else
                this._toast(msg.rules_error || this._t('gnome.prefs.mac_offline'));
            return;
        }
        if (msg.type !== 'config')
            return;
        if (typeof msg.relay_url === 'string')
            this._relay.set_text(msg.relay_url);
        if (typeof msg.auto_check_updates === 'boolean' && this._autoCheckRow) {
            this._updatingAutoCheck = true;
            this._autoCheckRow.active = msg.auto_check_updates;
            this._updatingAutoCheck = false;
        }
        if (!msg.settings)
            return;
        const settings = msg.settings;
        this._settings = settings;
        setText(this._patterns, (settings.otp_patterns || []).join('\n'));
        setText(this._keywords, (settings.otp_keywords || []).join('\n'));
        setText(this._excluded, (settings.otp_excluded_numbers || []).join('\n'));
    }

    _buildUpdatePage(window) {
        const page = new Adw.PreferencesPage({
            title: this._t('gnome.prefs.updates'),
            icon_name: 'software-update-available-symbolic',
        });
        const group = new Adw.PreferencesGroup({title: this._t('gnome.prefs.updates')});

        this._versionLabel = new Gtk.Label({
            label: '—',
            valign: Gtk.Align.CENTER,
            css_classes: ['dim-label'],
        });
        const versionRow = new Adw.ActionRow({
            title: this._t('gnome.prefs.current_version'),
        });
        versionRow.add_suffix(this._versionLabel);
        group.add(versionRow);

        this._autoCheckRow = new Adw.SwitchRow({
            title: this._t('gnome.prefs.auto_check'),
            active: true,
        });
        this._autoCheckRow.connect('notify::active', () => {
            if (this._updatingAutoCheck)
                return;
            this._send({type: 'config_update', auto_check_updates: this._autoCheckRow.active});
        });
        group.add(this._autoCheckRow);

        this._checkBtn = new Gtk.Button({
            label: this._t('gnome.prefs.check_now'),
            valign: Gtk.Align.CENTER,
        });
        this._checkBtn.connect('clicked', () => {
            this._send({type: 'control', action: 'check_update'});
        });
        this._updateStatusRow = new Adw.ActionRow({
            title: this._t('gnome.prefs.update_status'),
            subtitle: this._t('gnome.prefs.update_idle'),
        });
        this._updateStatusRow.add_suffix(this._checkBtn);
        group.add(this._updateStatusRow);

        this._installBtn = new Gtk.Button({
            label: this._t('gnome.prefs.install_now'),
            valign: Gtk.Align.CENTER,
            css_classes: ['suggested-action'],
        });
        this._installBtn.connect('clicked', () => {
            this._send({type: 'control', action: 'install_update'});
        });
        this._openPageBtn = new Gtk.Button({
            label: this._t('gnome.prefs.open_release'),
            valign: Gtk.Align.CENTER,
        });
        this._openPageBtn.connect('clicked', () => {
            if (!this._releasePageURL)
                return;
            const launcher = new Gtk.UriLauncher({uri: this._releasePageURL});
            launcher.launch(window, null, null);
        });
        this._availableRow = new Adw.ActionRow({
            title: '',
            visible: false,
        });
        this._availableRow.add_suffix(this._openPageBtn);
        this._availableRow.add_suffix(this._installBtn);
        group.add(this._availableRow);

        page.add(group);
        return page;
    }

    _applyUpdateStatus(st) {
        if (!this._versionLabel || !this._updateStatusRow)
            return;
        if (st.current_version)
            this._versionLabel.label = `v${st.current_version}`;
        this._releasePageURL = st.page_url || '';

        const busy = st.state === 'checking' || st.state === 'downloading' || st.state === 'installing';
        this._checkBtn.sensitive = !busy;
        this._installBtn.sensitive = !busy;

        this._availableRow.visible = st.state === 'available';
        if (st.state === 'available') {
            this._availableRow.title = this._t('gnome.prefs.update_available').replace('%s', st.latest_version || '');
            this._openPageBtn.visible = Boolean(this._releasePageURL);
        }

        let subtitle = this._t('gnome.prefs.update_idle');
        switch (st.state) {
        case 'checking':
            subtitle = this._t('gnome.prefs.update_checking');
            break;
        case 'up_to_date':
            subtitle = this._t('gnome.prefs.update_uptodate');
            break;
        case 'available':
            subtitle = this._t('gnome.prefs.update_available').replace('%s', st.latest_version || '');
            break;
        case 'downloading':
            subtitle = this._t('gnome.prefs.update_downloading');
            break;
        case 'installing':
            subtitle = this._t('gnome.prefs.update_installing');
            break;
        case 'installed':
            subtitle = this._t('gnome.prefs.update_installed').replace('%s', st.latest_version || '');
            this._toast(subtitle);
            break;
        case 'failed':
            subtitle = this._t('gnome.prefs.update_failed').replace('%s', st.error || '');
            break;
        }
        this._updateStatusRow.subtitle = subtitle;
    }

    _saveRelay() {
        const relay = this._relay.get_text().trim();
        if (!healthURL(relay)) {
            this._showTest(false, this._t('gnome.prefs.relay_invalid'));
            this._toast(this._t('gnome.prefs.relay_invalid'));
            return;
        }
        if (this._send({type: 'config_update', relay_url: relay}))
            this._toast(this._t('gnome.prefs.relay_saved'));
    }

    _saveRules() {
        if (!this._settings) {
            this._notify(this._t('gnome.prefs.mac_offline_read'));
            return;
        }
        const keywords = lines(getText(this._keywords));
        const nextSettings = Object.assign({}, this._settings, {
            otp_patterns: lines(getText(this._patterns)),
            otp_keywords: keywords,
            otp_excluded_numbers: lines(getText(this._excluded)),
        });
        if (this._send({type: 'config_update', settings: nextSettings}))
            this._toast(this._t('gnome.prefs.rules_pending'));
    }

    _testRelay() {
        const relay = this._relay.get_text().trim();
        const url = healthURL(relay);
        if (!url) {
            this._showTest(false, this._t('gnome.prefs.relay_invalid'));
            return;
        }
        this._showTest(null, this._t('gnome.prefs.testing'));
        const session = new Soup.Session();
        const message = Soup.Message.new('GET', url);
        session.send_and_read_async(message, GLib.PRIORITY_DEFAULT, null, (src, res) => {
            try {
                const bytes = src.send_and_read_finish(res);
                const code = message.get_status();
                const body = new TextDecoder().decode(bytes.get_data());
                if (code === 200 && body.includes('"status":"ok"'))
                    this._showTest(true, this._t('gnome.prefs.relay_ok'));
                else
                    this._showTest(false, this._t('gnome.prefs.relay_bad').replace('%s', `HTTP ${code}`));
            } catch (err) {
                this._showTest(false, this._t('gnome.prefs.relay_bad').replace('%s', String(err.message || err)));
            }
        });
    }

    _showTest(ok, text) {
        if (!this._testResult)
            return;
        this._testResult.label = text;
        this._testResult.remove_css_class('macbridge-ok');
        this._testResult.remove_css_class('macbridge-bad');
        if (ok === true)
            this._testResult.add_css_class('macbridge-ok');
        else if (ok === false)
            this._testResult.add_css_class('macbridge-bad');
    }

    _notify(text) {
        this._toast(text);
    }

    _toast(text) {
        if (this._window)
            this._window.add_toast(new Adw.Toast({title: text, timeout: 3}));
    }

    _send(obj) {
        if (!this._out) {
            this._notify(this._t('gnome.prefs.send_failed'));
            return false;
        }
        try {
            this._out.write_bytes(
                new GLib.Bytes(new TextEncoder().encode(`${JSON.stringify(obj)}\n`)),
                this._cancellable
            );
            return true;
        } catch (_err) {
            this._notify(this._t('gnome.prefs.send_failed'));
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

function textView() {
    const view = new Gtk.TextView({
        monospace: true,
        css_classes: ['macbridge-input'],
        wrap_mode: Gtk.WrapMode.WORD_CHAR,
        top_margin: 8,
        bottom_margin: 8,
        left_margin: 10,
        right_margin: 10,
    });
    return view;
}

function saveGroup(save) {
    const box = new Gtk.Box({
        orientation: Gtk.Orientation.HORIZONTAL,
        margin_top: 6,
        margin_bottom: 6,
        margin_start: 12,
        margin_end: 12,
    });
    save.hexpand = true;
    box.append(save);
    const group = new Adw.PreferencesGroup();
    group.add(box);
    return group;
}

function saveButton(label, onClick) {
    const button = new Gtk.Button({
        label,
        hexpand: false,
        halign: Gtk.Align.END,
        css_classes: ['suggested-action'],
    });
    button.connect('clicked', onClick);
    return button;
}

function editorGroup(title, view, placeholder, height) {
    const group = new Adw.PreferencesGroup({title});
    const row = new Adw.PreferencesRow({activatable: false, selectable: false});
    const scroll = new Gtk.ScrolledWindow({
        child: view,
        vexpand: false,
        hscrollbar_policy: Gtk.PolicyType.NEVER,
        propagate_natural_height: false,
        css_classes: ['macbridge-editor'],
    });
    scroll.set_min_content_height(height);
    scroll.set_max_content_height(height);
    const hint = new Gtk.Label({
        label: placeholder,
        xalign: 0,
        yalign: 0,
        wrap: true,
        wrap_mode: Gtk.WrapMode.CHAR,
        margin_start: 10,
        margin_end: 10,
        margin_top: 8,
        margin_bottom: 8,
        can_target: false,
        css_classes: ['dim-label'],
    });
    const overlay = new Gtk.Overlay({child: scroll});
    overlay.add_overlay(hint);
    overlay.set_measure_overlay(hint, false);
    overlay.set_overflow(Gtk.Overflow.HIDDEN);
    overlay.connect('notify::width', () => {
        const width = overlay.get_width();
        if (width > 24)
            hint.set_size_request(width - 20, -1);
    });
    view.get_buffer().connect('changed', () => {
        hint.visible = getText(view).length === 0;
    });
    row.set_child(overlay);
    group.add(row);
    return group;
}

function healthURL(relay) {
    const trimmed = String(relay || '').trim();
    if (!/^wss?:\/\/.+\/ws$/.test(trimmed))
        return null;
    return trimmed.replace(/^wss:/, 'https:').replace(/^ws:/, 'http:').replace(/\/ws$/, '/healthz');
}

function installResultColors() {
    const provider = new Gtk.CssProvider();
    provider.load_from_string(`
        label.macbridge-ok { color: @success_color; }
        label.macbridge-bad { color: @error_color; }
        scrolledwindow.macbridge-editor,
        textview.macbridge-input,
        textview.macbridge-input text {
            background-color: transparent;
            border: none;
            box-shadow: none;
        }
    `);
    Gtk.StyleContext.add_provider_for_display(
        Gdk.Display.get_default(),
        provider,
        Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
    );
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
