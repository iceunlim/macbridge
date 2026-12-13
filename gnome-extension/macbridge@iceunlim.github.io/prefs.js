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
            title: this._t('gnome.prefs.connection'),
            icon_name: 'network-transmit-receive-symbolic',
        });
        this._lanGroup = new Adw.PreferencesGroup({
            title: this._t('gnome.prefs.lan_group'),
            description: this._t('gnome.prefs.lan_peer_sub'),
        });
        const scan = new Gtk.Button({
            label: this._t('gnome.prefs.scan'),
            valign: Gtk.Align.CENTER,
        });
        scan.connect('clicked', () => this._send({type: 'control', action: 'scan_lan'}));
        this._lanGroup.set_header_suffix(scan);
        this._pairBanner = new Adw.ActionRow({
            title: '',
            visible: false,
        });
        this._lanGroup.add(this._pairBanner);
        this._lanPeer = new Adw.EntryRow({
            title: this._t('gnome.prefs.lan_peer'),
            show_apply_button: false,
        });
        this._lanPeer.set_tooltip_text(this._t('gnome.prefs.lan_peer_sub'));
        const pairManual = new Gtk.Button({
            label: this._t('gnome.prefs.pair'),
            valign: Gtk.Align.CENTER,
        });
        pairManual.connect('clicked', () => this._pairManual());
        this._lanPeer.add_suffix(pairManual);
        this._lanGroup.add(this._lanPeer);
        this._dynamicRows = [];
        this._discovered = [];
        this._trusted = [];
        this._connectedIDs = [];
        this._pairing = false;
        relayPage.add(this._lanGroup);

        this._loadingConfig = false;
        this._savedRelayEnabled = false;
        this._savedRelayURL = '';
        this._savedRulesKey = null;

        const relayGroup = new Adw.PreferencesGroup({title: this._t('gnome.prefs.relay_group')});
        this._relayEnabled = new Adw.SwitchRow({
            title: this._t('gnome.prefs.relay_enabled'),
            subtitle: this._t('gnome.prefs.relay_enabled_sub'),
            active: false,
        });
        this._relayEnabled.connect('notify::active', () => {
            if (this._relayRow)
                this._relayRow.visible = this._relayEnabled.active;
            if (!this._loadingConfig)
                this._commitConnection(false);
        });
        relayGroup.add(this._relayEnabled);
        this._relay = new Adw.EntryRow({
            title: this._t('gnome.prefs.server'),
            show_apply_button: false,
        });
        this._relay.connect('entry-activated', () => this._commitConnection(true));
        const relayFocus = new Gtk.EventControllerFocus();
        relayFocus.connect('leave', () => this._commitConnection(true));
        this._relay.add_controller(relayFocus);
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
        this._relayRow = this._relay;
        this._relayRow.visible = false;
        relayGroup.add(this._relayRow);
        relayPage.add(relayGroup);

        const otpPage = new Adw.PreferencesPage({
            title: this._t('gnome.prefs.otp'),
            icon_name: 'dialog-password-symbolic',
        });
        this._patterns = textView(() => this._commitRules());
        this._keywords = textView(() => this._commitRules());
        this._excluded = textView(() => this._commitRules());
        otpPage.add(editorGroup(this._t('gnome.prefs.patterns'), this._patterns, this._t('gnome.prefs.placeholder_patterns'), 96));
        otpPage.add(editorGroup(this._t('gnome.prefs.keywords'), this._keywords, this._t('gnome.prefs.placeholder_keywords'), 72));
        otpPage.add(editorGroup(this._t('gnome.prefs.excluded'), this._excluded, this._t('gnome.prefs.placeholder_excluded'), 72));

        const updatePage = this._buildUpdatePage(window);

        window.add(relayPage);
        window.add(otpPage);
        window.add(updatePage);
        this._cancellable = new Gio.Cancellable();
        window.connect('close-request', () => {
            this._commitConnection(false);
            this._commitRules();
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
        if (msg.type === 'status') {
            this._renderPeers();
            return;
        }
        if (msg.type === 'lan_peers') {
            this._discovered = Array.isArray(msg.discovered_peers) ? msg.discovered_peers : [];
            this._trusted = Array.isArray(msg.trusted_peers) ? msg.trusted_peers : [];
            this._connectedIDs = Array.isArray(msg.connected_ids) ? msg.connected_ids : [];
            this._renderPeers();
            return;
        }
        if (msg.type === 'pair_status') {
            this._applyPairStatus(msg);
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
        this._loadingConfig = true;
        if (typeof msg.relay_url === 'string' && this._relay) {
            this._relay.set_text(msg.relay_url);
            this._savedRelayURL = msg.relay_url.trim();
        }
        if (this._relayEnabled && this._relayRow) {
            const enabled = typeof msg.relay_enabled === 'boolean'
                ? msg.relay_enabled
                : (typeof msg.relay_url === 'string' && msg.relay_url.trim() !== '');
            this._relayEnabled.active = enabled;
            this._relayRow.visible = enabled;
            this._savedRelayEnabled = enabled;
        }
        if (typeof msg.auto_check_updates === 'boolean' && this._autoCheckRow) {
            this._updatingAutoCheck = true;
            this._autoCheckRow.active = msg.auto_check_updates;
            this._updatingAutoCheck = false;
        }
        this._loadingConfig = false;
        if (!msg.settings)
            return;
        const settings = msg.settings;
        this._settings = settings;
        setText(this._patterns, (settings.otp_patterns || []).join('\n'));
        setText(this._keywords, (settings.otp_keywords || []).join('\n'));
        setText(this._excluded, (settings.otp_excluded_numbers || []).join('\n'));
        this._savedRulesKey = this._rulesKey();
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

    _applyPairStatus(msg) {
        const state = msg.pair_state || '';
        this._pairing = state === 'pending';
        if (!this._pairBanner)
            return;
        if (state === 'pending' && msg.pair_code) {
            this._pairBanner.title = this._t('gnome.prefs.pair_code').replace('%s', msg.pair_code);
            this._pairBanner.visible = true;
            return;
        }
        if (state === 'paired') {
            this._pairBanner.visible = false;
            this._toast(this._t('gnome.prefs.pair_ok').replace('%s', msg.peer_name || ''));
            return;
        }
        if (state === 'rejected') {
            this._pairBanner.title = this._t('gnome.prefs.pair_rejected');
            this._pairBanner.visible = true;
            return;
        }
        if (state === 'failed') {
            this._pairBanner.title = this._t('gnome.prefs.pair_failed').replace('%s', msg.error || '');
            this._pairBanner.visible = true;
        }
    }

    _renderPeers() {
        if (!this._lanGroup)
            return;
        const rows = this._dynamicRows || [];
        for (let i = 0; i < rows.length; i++)
            this._lanGroup.remove(rows[i]);
        this._dynamicRows = [];
        if (this._lanPeer)
            this._lanGroup.remove(this._lanPeer);
        const trusted = this._trusted || [];
        const trustedIDs = {};
        for (let i = 0; i < trusted.length; i++) {
            const peer = trusted[i];
            if (peer && peer.device_id)
                trustedIDs[peer.device_id] = true;
            this._addPeerRow(peer, true);
        }
        const discovered = this._discovered || [];
        for (let i = 0; i < discovered.length; i++) {
            const peer = discovered[i];
            if (!peer || trustedIDs[peer.device_id])
                continue;
            this._addPeerRow(peer, false);
        }
        if (this._lanPeer)
            this._lanGroup.add(this._lanPeer);
    }

    _addPeerRow(peer, paired) {
        const name = peer.name || String(peer.device_id || '').slice(0, 8) || this._t('gnome.prefs.lan_peer');
        let subtitle = '';
        if (paired) {
            const online = (this._connectedIDs || []).indexOf(peer.device_id) >= 0;
            subtitle = online ? this._t('gnome.connected') : this._t('gnome.prefs.paired');
        } else {
            subtitle = `${peer.host}:${peer.port}`;
        }
        const row = new Adw.ActionRow({title: name, subtitle: subtitle});
        const button = new Gtk.Button({
            label: this._t(paired ? 'gnome.prefs.remove' : 'gnome.prefs.pair'),
            valign: Gtk.Align.CENTER,
        });
        button.connect('clicked', () => {
            if (paired) {
                this._send({type: 'unpair_mac', device_id: peer.device_id});
                return;
            }
            if (this._pairing)
                return;
            this._send({type: 'pair_lan', host: peer.host, port: peer.port});
        });
        row.add_suffix(button);
        this._lanGroup.add(row);
        this._dynamicRows.push(row);
    }

    _pairManual() {
        const raw = this._lanPeer ? this._lanPeer.get_text().trim() : '';
        if (!validLANPeer(raw)) {
            this._toast(this._t('gnome.prefs.lan_peer_invalid'));
            return;
        }
        const idx = raw.lastIndexOf(':');
        const host = raw.slice(0, idx);
        const port = Number(raw.slice(idx + 1));
        if (this._pairing)
            return;
        this._send({type: 'pair_lan', host, port});
    }

    _commitConnection(showInvalid) {
        if (this._loadingConfig || this._closing)
            return;
        const relayOn = Boolean(this._relayEnabled && this._relayEnabled.active);
        const relay = this._relay ? this._relay.get_text().trim() : '';
        const urlOK = Boolean(healthURL(relay));
        if (relayOn && !urlOK) {
            if (showInvalid && relay !== '')
                this._showTest(false, this._t('gnome.prefs.relay_invalid'));
            return;
        }
        if (relayOn === this._savedRelayEnabled && (!relayOn || relay === this._savedRelayURL))
            return;
        const msg = {
            type: 'config_update',
            relay_enabled: relayOn,
        };
        if (urlOK)
            msg.relay_url = relay;
        if (this._send(msg)) {
            this._savedRelayEnabled = relayOn;
            if (urlOK)
                this._savedRelayURL = relay;
        }
    }

    _rulesKey() {
        return JSON.stringify({
            p: lines(getText(this._patterns)),
            k: lines(getText(this._keywords)),
            e: lines(getText(this._excluded)),
        });
    }

    _commitRules() {
        if (this._loadingConfig || this._closing || !this._settings)
            return;
        const nextKey = this._rulesKey();
        if (nextKey === this._savedRulesKey)
            return;
        const keywords = lines(getText(this._keywords));
        const nextSettings = Object.assign({}, this._settings, {
            otp_patterns: lines(getText(this._patterns)),
            otp_keywords: keywords,
            otp_excluded_numbers: lines(getText(this._excluded)),
        });
        if (this._send({type: 'config_update', settings: nextSettings}))
            this._savedRulesKey = nextKey;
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

function textView(onBlur) {
    const view = new Gtk.TextView({
        monospace: true,
        css_classes: ['macbridge-input'],
        wrap_mode: Gtk.WrapMode.WORD_CHAR,
        top_margin: 8,
        bottom_margin: 8,
        left_margin: 10,
        right_margin: 10,
    });
    if (onBlur) {
        const focus = new Gtk.EventControllerFocus();
        focus.connect('leave', onBlur);
        view.add_controller(focus);
    }
    return view;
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

function validLANPeer(raw) {
    const match = /^(.+):(\d+)$/.exec(String(raw || '').trim());
    if (!match || !match[1])
        return false;
    const port = Number(match[2]);
    return Number.isInteger(port) && port > 0 && port <= 65535;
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
