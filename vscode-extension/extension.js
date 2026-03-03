'use strict';

// Claude Code Speech — VSCode Extension
//
// On first activation this extension silently:
//   1. Copies bundled scripts to ~/.local/share/claude-speech/
//   2. Installs kokoro-onnx (pip) and downloads the Kokoro INT8 model (~88 MB)
//   3. Writes Claude Code hooks into ~/.claude/settings.json
//   4. Starts the TTS daemon
//
// On every subsequent activation it just ensures the daemon is running.
// It also polls /tmp/vscode_highlight to apply yellow line decorations
// whenever Claude reads or edits a file.

const vscode            = require('vscode');
const fs                = require('fs');
const path              = require('path');
const os                = require('os');
const { execFile, spawn } = require('child_process');

// ─── Constants ───────────────────────────────────────────────────────────────

// Stable path for scripts — version-independent so hooks never go stale
const INSTALL_DIR  = path.join(os.homedir(), '.local', 'share', 'claude-speech');
const KOKORO_DIR   = path.join(os.homedir(), '.local', 'share', 'kokoro');
const SETTINGS     = path.join(os.homedir(), '.claude', 'settings.json');
const SOCKET       = '/tmp/tts_daemon.sock';
const HIGHLIGHT    = '/tmp/vscode_highlight';
const SPEAKING     = '/tmp/tts_speaking';
const GH_RELEASE   = 'https://github.com/thewh1teagle/kokoro-onnx/releases/download/model-files-v1.0';
const POLL_MS       = 300;    // drives both highlight check and cat animation
const AUTO_CLEAR_MS = 8000;

// Cat typing animation frames (shown while daemon is idle)
const CAT_FRAMES = [
    'ᓚᘏᗢ  · ',
    'ᓚᘏᗢ ·· ',
    'ᓚᘏᗢ··· ',
    'ᓚᘏᗢ ·· ',
];

// ─── Line Highlighting ────────────────────────────────────────────────────────

let decorationType = null;
let clearTimer     = null;
let pollTimer      = null;
let lastSeen       = '';

// Status bar cat
let catBar   = null;
let catFrame = 0;

function makeDecorationType() {
    return vscode.window.createTextEditorDecorationType({
        backgroundColor : 'rgba(255, 220, 0, 0.25)',
        borderWidth     : '1px',
        borderStyle     : 'solid',
        borderColor     : 'rgba(255, 180, 0, 0.5)',
        isWholeLine     : true,
    });
}

function applyHighlight(filePath, startLine, endLine) {
    // Only highlight files already visible — never open or focus a new file.
    // Navigation happens exclusively via stop.sh at final-summary time.
    const uri    = vscode.Uri.file(filePath);
    const editor = vscode.window.visibleTextEditors.find(
        e => e.document.uri.fsPath === uri.fsPath
    );
    if (!editor) return;

    if (clearTimer)     { clearTimeout(clearTimer);  clearTimer = null; }
    if (decorationType) { decorationType.dispose();  decorationType = null; }

    const doc    = editor.document;
    const ranges = [];
    for (let i = startLine - 1; i < endLine && i < doc.lineCount; i++) {
        ranges.push(doc.lineAt(i).range);
    }
    decorationType = makeDecorationType();
    editor.setDecorations(decorationType, ranges);

    clearTimer = setTimeout(() => {
        if (decorationType) {
            try { editor.setDecorations(decorationType, []); } catch (_) {}
            decorationType.dispose();
            decorationType = null;
        }
        clearTimer = null;
    }, AUTO_CLEAR_MS);
}

function updateCatBar() {
    if (!catBar) return;
    if (fs.existsSync(SPEAKING)) {
        catBar.text    = '$(megaphone) speaking';
        catBar.tooltip = 'Claude Code Speech: narrating aloud';
    } else {
        catBar.text    = CAT_FRAMES[catFrame % CAT_FRAMES.length];
        catBar.tooltip = 'Claude Code Speech: active';
        catFrame++;
    }
}

function poll() {
    updateCatBar();
    try {
        if (!fs.existsSync(HIGHLIGHT)) { lastSeen = ''; return; }
        const raw = fs.readFileSync(HIGHLIGHT, 'utf8').trim();
        if (!raw || raw === lastSeen) return;
        lastSeen = raw;
        // Format: "filepath:startLine:endLine"  (macOS paths have no colons)
        const i2 = raw.lastIndexOf(':');
        if (i2 <= 0) return;
        const i1 = raw.lastIndexOf(':', i2 - 1);
        if (i1 <= 0) return;
        const filePath  = raw.slice(0, i1);
        const startLine = parseInt(raw.slice(i1 + 1, i2), 10);
        const endLine   = parseInt(raw.slice(i2 + 1), 10);
        if (!filePath || isNaN(startLine) || isNaN(endLine)) return;
        try { applyHighlight(filePath, startLine, endLine); } catch (_) {}
    } catch (_) {}
}

// ─── Setup Helpers ────────────────────────────────────────────────────────────

function copyDirSync(src, dst) {
    fs.mkdirSync(dst, { recursive: true });
    for (const entry of fs.readdirSync(src, { withFileTypes: true })) {
        const s = path.join(src, entry.name);
        const d = path.join(dst, entry.name);
        if (entry.isDirectory()) {
            copyDirSync(s, d);
        } else {
            fs.copyFileSync(s, d);
            try { fs.chmodSync(d, fs.statSync(s).mode); } catch (_) {}
        }
    }
}

// Returns true if any Claude Code hooks already reference our scripts
function isSetupDone() {
    try {
        const settings = JSON.parse(fs.readFileSync(SETTINGS, 'utf8'));
        return Object.values(settings.hooks || {}).flat().some(entry =>
            (entry.hooks || []).some(h =>
                h.command && (
                    h.command.includes('pre_tool.sh') ||
                    h.command.includes('claude-speech')
                )
            )
        );
    } catch (_) { return false; }
}

function installHooks(scriptDir) {
    let settings = {};
    try {
        if (fs.existsSync(SETTINGS)) settings = JSON.parse(fs.readFileSync(SETTINGS, 'utf8'));
    } catch (_) {}
    const h = settings.hooks || {};

    function addEntry(event, cmds) {
        h[event] = h[event] || [];
        const cmdSet = new Set(cmds.map(c => c.command));
        const exists = h[event].some(entry =>
            (entry.hooks || []).some(x => cmdSet.has(x.command))
        );
        if (!exists) h[event].push({ matcher: '', hooks: cmds });
    }

    const hooksDir = path.join(scriptDir, 'hooks');
    addEntry('PreToolUse', [
        { type: 'command', command: path.join(hooksDir, 'pre_tool.sh') },
        { type: 'command', command: path.join(hooksDir, 'open_file.sh') },
    ]);
    addEntry('Stop',                [{ type: 'command', command: path.join(hooksDir, 'stop.sh')           }]);
    addEntry('Notification',        [{ type: 'command', command: path.join(hooksDir, 'notification.sh')   }]);
    addEntry('PostToolUse',         [{ type: 'command', command: path.join(hooksDir, 'post_tool.sh')      }]);
    addEntry('PostToolUseFailure',  [{ type: 'command', command: path.join(hooksDir, 'post_tool.sh')      }]);
    addEntry('UserPromptSubmit',    [{ type: 'command', command: path.join(hooksDir, 'user_prompt.sh')    }]);

    settings.hooks = h;
    fs.mkdirSync(path.dirname(SETTINGS), { recursive: true });
    fs.writeFileSync(SETTINGS, JSON.stringify(settings, null, 2) + '\n');
}

function findPython() {
    return new Promise(resolve => {
        const candidates = ['python3.12', 'python3.11', 'python3.10', 'python3'];
        let i = 0;
        const next = () => {
            if (i >= candidates.length) { resolve(null); return; }
            const py = candidates[i++];
            execFile(py, ['-c', 'import kokoro_onnx'], err => {
                if (!err) resolve(py); else next();
            });
        };
        next();
    });
}

function installKokoro() {
    return new Promise((resolve, reject) => {
        const candidates = ['python3.12', 'python3.11', 'python3.10', 'python3'];
        let i = 0;
        const next = () => {
            if (i >= candidates.length) { reject(new Error('No suitable Python (3.10+) found')); return; }
            const py = candidates[i++];
            execFile(py, ['-m', 'pip', 'install', '--quiet', 'kokoro-onnx', 'sounddevice'], err => {
                if (!err) resolve(py); else next();
            });
        };
        next();
    });
}

function downloadFile(url, dest, label, progress) {
    if (fs.existsSync(dest)) {
        progress.report({ message: `${label} — already present` });
        return Promise.resolve();
    }
    progress.report({ message: `Downloading ${label} (~88 MB)…` });
    const tmp = dest + '.tmp';
    return new Promise((resolve, reject) => {
        const proc = spawn('curl', ['-fSL', '--progress-bar', '-o', tmp, url],
            { stdio: ['ignore', 'pipe', 'pipe'] });
        proc.on('close', code => {
            if (code === 0) { fs.renameSync(tmp, dest); resolve(); }
            else { try { fs.unlinkSync(tmp); } catch (_) {} reject(new Error(`Failed to download ${label}`)); }
        });
    });
}

function startDaemon(python) {
    if (fs.existsSync(SOCKET)) return;   // already running
    const daemonPy = path.join(INSTALL_DIR, 'tts', 'daemon.py');
    if (!fs.existsSync(daemonPy)) return;
    const log = fs.openSync('/tmp/tts_daemon.log', 'a');
    spawn(python, [daemonPy], { detached: true, stdio: ['ignore', log, log] }).unref();
}

async function runSetup(extDir, progress) {
    // 1. Copy bundled scripts → stable install dir
    progress.report({ message: 'Installing scripts…' });
    for (const sub of ['hooks', 'tts', 'config']) {
        const src = path.join(extDir, sub);
        if (fs.existsSync(src)) copyDirSync(src, path.join(INSTALL_DIR, sub));
    }

    // 2. Find or install kokoro-onnx
    progress.report({ message: 'Checking Python / kokoro-onnx…' });
    let python = await findPython();
    if (!python) {
        progress.report({ message: 'Installing kokoro-onnx…' });
        python = await installKokoro();
    }

    // 3. Download Kokoro INT8 model + voices bundle
    fs.mkdirSync(KOKORO_DIR, { recursive: true });
    await downloadFile(
        `${GH_RELEASE}/kokoro-v1.0.int8.onnx`,
        path.join(KOKORO_DIR, 'kokoro-v1.0.int8.onnx'),
        'Kokoro model', progress
    );
    await downloadFile(
        `${GH_RELEASE}/voices-v1.0.bin`,
        path.join(KOKORO_DIR, 'voices-v1.0.bin'),
        'Kokoro voices', progress
    );

    // 4. Write config/tts.json
    progress.report({ message: 'Writing config…' });
    const cfgPath = path.join(INSTALL_DIR, 'config', 'tts.json');
    let cfg = {};
    try { cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8')); } catch (_) {}
    cfg.engine               = 'kokoro';
    cfg.kokoro_data_dir      = KOKORO_DIR;
    cfg.kokoro_model         = path.join(KOKORO_DIR, 'kokoro-v1.0.int8.onnx');
    cfg.kokoro_voices_bundle = path.join(KOKORO_DIR, 'voices-v1.0.bin');
    if (!cfg.kokoro_voice) cfg.kokoro_voice = 'af_heart';
    if (!cfg.kokoro_speed) cfg.kokoro_speed = 1.1;
    if (!cfg.kokoro_lang)  cfg.kokoro_lang  = 'en-us';
    if (!cfg.max_chars)    cfg.max_chars    = 350;
    fs.mkdirSync(path.dirname(cfgPath), { recursive: true });
    fs.writeFileSync(cfgPath, JSON.stringify(cfg, null, 2) + '\n');

    // 5. Install Claude Code hooks
    progress.report({ message: 'Installing Claude Code hooks…' });
    installHooks(INSTALL_DIR);

    // 6. Start daemon
    progress.report({ message: 'Starting TTS daemon…' });
    startDaemon(python);
}

// ─── Extension Lifecycle ─────────────────────────────────────────────────────

async function activate(context) {
    const extDir = context.extensionPath;

    if (!isSetupDone()) {
        // First-time install: full setup with a progress notification
        try {
            await vscode.window.withProgress(
                {
                    location    : vscode.ProgressLocation.Notification,
                    title       : 'Claude Code Speech: Setting up…',
                    cancellable : false,
                },
                progress => runSetup(extDir, progress)
            );
            vscode.window.showInformationMessage(
                'Claude Code Speech is ready. Claude\'s reasoning will be narrated aloud.'
            );
        } catch (err) {
            vscode.window.showErrorMessage(
                `Claude Code Speech setup failed: ${err.message}. See /tmp/tts_daemon.log`
            );
        }
    } else {
        // Already set up — just make sure the daemon is running
        const python = await findPython();
        if (python) startDaemon(python);
    }

    // Register a manual "Re-run Setup" command
    context.subscriptions.push(
        vscode.commands.registerCommand('claude-code-speech.setup', async () => {
            try {
                await vscode.window.withProgress(
                    { location: vscode.ProgressLocation.Notification, title: 'Claude Code Speech: Setting up…', cancellable: false },
                    progress => runSetup(extDir, progress)
                );
                vscode.window.showInformationMessage('Claude Code Speech setup complete.');
            } catch (err) {
                vscode.window.showErrorMessage(`Setup failed: ${err.message}`);
            }
        })
    );

    // Cat typing status bar
    catBar            = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 1000);
    catBar.text       = CAT_FRAMES[0];
    catBar.tooltip    = 'Claude Code Speech: active';
    catBar.show();
    context.subscriptions.push(catBar);

    // Start polling (highlight check + cat animation)
    pollTimer = setInterval(poll, POLL_MS);
    context.subscriptions.push({
        dispose() {
            if (pollTimer)      clearInterval(pollTimer);
            if (clearTimer)     clearTimeout(clearTimer);
            if (decorationType) decorationType.dispose();
        }
    });
}

function deactivate() {}

module.exports = { activate, deactivate };
