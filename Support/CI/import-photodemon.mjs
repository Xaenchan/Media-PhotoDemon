// import-photodemon.mjs v1.0.0
// Import the checked-out VB6 project with the pinned twinBASIC IDE and save a
// new .twinproj. The Windows job supplies the IDE, harness, and a fresh work
// directory. All compatibility adjustments are made to that temporary copy.

import { execFileSync } from 'node:child_process';
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [repo, work, ide, harness] = process.argv.slice(2);
const port = Number(process.env.PD_WEBVIEW2_DEBUG_PORT);
if (process.platform !== 'win32' || !repo || !work || !ide || !harness ||
    !Number.isInteger(port) || port < 1 || port > 65535) {
  throw new Error('Usage on Windows: node import-photodemon.mjs <checkout> <fresh work dir> <IDE exe> <harness directory>');
}
const harnessModule = (file) => import(pathToFileURL(path.join(harness, 'scripts', 'lib', file)));
const { attachIde, desktopWindows, launchIde, shutdownIde, sleep, wantShow } = await harnessModule('tb-ide.mjs');
const { readConsole } = await harnessModule('tb-ide-console.mjs');
const { pressKey } = await harnessModule('tb-operate.mjs');
const { packTree, unpackProject } = await harnessModule('tb-project.mjs');

const staged = path.join(work, 'vb6');
const project = path.join(work, 'PhotoDemon.twinproj');
const logDir = path.resolve(process.env.PD_BUILD_LOGS || path.join(work, 'logs'));
mkdirSync(logDir, { recursive: true });
const stagedVbp = path.join(staged, 'PhotoDemon.vbp');
const resourceName = 'CUSTOM/MAINRES';

function stageFile(relative, optional = false) {
  const input = path.resolve(repo, relative);
  const local = path.relative(repo, input);
  if (!local || local.split(path.sep)[0] === '..' || path.isAbsolute(local)) {
    throw new Error(`Project file is outside the checkout: ${relative}`);
  }
  if (optional && !existsSync(input)) return;
  const output = path.join(staged, local);
  mkdirSync(path.dirname(output), { recursive: true });
  copyFileSync(input, output);
  return output;
}

// BETA 1055's documented named resource importer bug also matters for this
// project. Keep the original payload and insert it by name into the exported
// project tree, leaving the VB6 files and source-level LoadResData call intact.
function stageResources(file) {
  const bytes = readFileSync(file);
  const kept = [];
  let custom;
  for (let offset = 0; offset < bytes.length;) {
    const dataSize = bytes.readUInt32LE(offset);
    const headerSize = bytes.readUInt32LE(offset + 4);
    const dataOffset = offset + headerSize;
    const end = dataOffset + dataSize;
    const next = end + ((4 - (end % 4)) % 4);
    if (headerSize < 24 || next > bytes.length) throw new Error('Invalid PhotoDemon .res record');
    let cursor = offset + 8;
    const readIdentifier = () => {
      const start = cursor;
      if (bytes.readUInt16LE(cursor) === 0xffff) {
        cursor += 4;
        return bytes.readUInt16LE(start + 2);
      }
      while (cursor < dataOffset && bytes.readUInt16LE(cursor) !== 0) cursor += 2;
      if (cursor >= dataOffset) throw new Error('Invalid PhotoDemon .res identifier');
      const value = bytes.toString('utf16le', start, cursor);
      cursor += 2;
      return value;
    };
    const type = readIdentifier();
    const name = readIdentifier();
    if (typeof type === 'number') {
      kept.push(bytes.subarray(offset, next));
    } else if (type === 'CUSTOM' && name === 'MAINRES' && !custom && dataSize > 0) {
      custom = bytes.subarray(dataOffset, end);
    } else {
      throw new Error(`Unexpected named resource ${type}/${name}; review the twinBASIC import workaround.`);
    }
    offset = next;
  }
  if (!custom) throw new Error(`Cannot find ${resourceName} in the PhotoDemon resource file`);
  writeFileSync(file, Buffer.concat(kept));
  return custom;
}

stageFile('PhotoDemon.vbp');
const vbp = new TextDecoder('windows-1252').decode(readFileSync(stagedVbp));
if (!/^Type=Exe\s*$/m.test(vbp)) throw new Error('PhotoDemon.vbp is not a Standard EXE project');
for (const [, kind, entry] of vbp.matchAll(/^(Module|Class|Form|UserControl|PropertyPage|Designer)=(.+)$/gm)) {
  const relative = entry.replace(/^[^;]+;\s*/, '').trim().replace(/^"|"$/g, '');
  stageFile(relative);
  // A .frm/.ctl's binary data is stored next to its text.
  if (kind === 'Form') stageFile(relative.replace(/\.frm$/i, '.frx'), true);
  if (kind === 'UserControl') stageFile(relative.replace(/\.ctl$/i, '.ctx'), true);
  if (kind === 'PropertyPage') stageFile(relative.replace(/\.pag$/i, '.pgx'), true);
  if (kind === 'Designer') stageFile(relative.replace(/\.dsr$/i, '.dsx'), true);
}
const resFile = /^ResFile32="([^"]+)"\s*$/m.exec(vbp)?.[1];
if (!resFile) throw new Error('PhotoDemon.vbp does not name a resource file');
const mainResource = stageResources(stageFile(resFile));

async function waitFor(label, read) {
  const deadline = Date.now() + 180_000;
  do {
    const result = await read();
    if (result) return result;
    await sleep(500);
  } while (Date.now() < deadline);
  throw new Error(`${label} timed out after 180 seconds`);
}

let handle;
let client;
try {
  console.log(`Importing ${stagedVbp}`);
  // The documented command-line VBP route imports without the New Project
  // Options dialog. Saving IDE settings here lets the fresh runner retain the
  // licence agreement for the subsequent build process.
  // The hosted WebView2 opened its IDE window without writing DevToolsActivePort
  // where the harness expects it. Use a fixed local port on the single-job runner.
  handle = await launchIde({ exe: ide, project: stagedVbp, port, show: wantShow(), flags: ['--no-update-recent-files'] });
  console.log(`twinBASIC IDE PID ${handle.pid}, requested WebView2 port ${handle.port}`);
  client = await attachIde(handle.port);
  if (!client || client.pageBlocked) {
    for (const address of ['127.0.0.1', '[::1]']) {
      try {
        const result = await fetch(`http://${address}:${handle.port}/json/list`, { signal: AbortSignal.timeout(3000) });
        const pages = result.ok ? (await result.json()).map(({ type, url }) => ({ type, url })) : [];
        console.log(`WebView2 discovery ${address}: HTTP ${result.status} ${JSON.stringify(pages)}`);
      } catch (failure) {
        console.log(`WebView2 discovery ${address}: ${failure.cause?.code ?? failure.message}`);
      }
    }
    const diagnostics = execFileSync('powershell.exe', ['-NoProfile', '-NonInteractive', '-Command', String.raw`
      Get-CimInstance Win32_Process -Filter "Name='msedgewebview2.exe'" |
        Where-Object { $_.CommandLine -match 'tbbuild-wv2-' -and $_.CommandLine -notmatch ' --type=' } |
        ForEach-Object {
          $flags = [regex]::Matches($_.CommandLine, '--(?:remote-debugging[^\s"]*|no-startup-window)')
          "WebView2 PID $($_.ProcessId) debug flags: $($flags.Value -join ', ')"
          Get-NetTCPConnection -OwningProcess $_.ProcessId -State Listen -ErrorAction SilentlyContinue |
            ForEach-Object { "WebView2 listener: $($_.LocalAddress):$($_.LocalPort)" }
        }
      foreach ($location in 'HKLM:/Software/Policies/Microsoft/Edge', 'HKCU:/Software/Policies/Microsoft/Edge') {
        Get-ItemProperty -Path $location -ErrorAction SilentlyContinue |
          Select-Object DeveloperToolsAvailability, RemoteDebuggingAllowed | ConvertTo-Json -Compress
      }
    `], { encoding: 'utf8', timeout: 15000 });
    console.log(diagnostics.trim());
    const windows = await desktopWindows(handle.desktop ?? 'Default', { children: true })
      .then((list) => list.filter((win) => win.pid === handle.pid))
      .catch((failure) => failure.message);
    const details = JSON.stringify(windows, null, 2);
    writeFileSync(path.join(logDir, 'ide-startup-windows.json'), details);
    for (const dir of handle.folders) {
      if (existsSync(dir)) console.log(`IDE folder ${dir}: ${readdirSync(dir).join(', ')}`);
    }
    const titles = Array.isArray(windows)
      ? [...new Set(windows.filter((win) => win.title).map((win) => win.title))]
      : [windows];
    throw new Error(`Cannot attach to the twinBASIC WebView2 IDE. Window texts: ${titles.join(' | ') || '(none)'}`);
  }

  await waitFor('PhotoDemon.vbp import', async () => {
    const state = await client.evaluate(`(() => {
      const agreement = document.getElementById('agreementAgree');
      if (agreement?.getBoundingClientRect().width) return 'agreement';
      const error = [...document.querySelectorAll('.modalDialogContainer')]
        .filter((element) => element.getBoundingClientRect().width)
        .map((element) => element.innerText)
        .find((message) => /LoadProject failed|Error reading file/i.test(message));
      if (error) return { error };
      if (typeof fs === 'undefined' || !fs.tree?.rootFolder?.entries) return false;
      const name = Object.keys(fs.tree.rootFolder.entries)[0];
      return !!fs.tree.resolvePath('twinbasic:/' + name + '/Sources/__IMPORT_LOG.md');
    })()`);
    if (state === 'agreement') {
      if (process.env.PD_ACCEPT_TWINBASIC_LICENCE !== 'true') {
        throw new Error('The IDE needs its licence accepted. Review it and select the licence input when dispatching.');
      }
      await client.evaluate("document.getElementById('agreementAgree').click(); true");
      return false;
    }
    if (state?.error) throw new Error(state.error);
    return state;
  });
  const licence = await waitFor('IDE licence status', () => client.evaluate(
    "typeof licenceIsSet !== 'undefined' && licenceIsSet && compilerLicence.innerText.trim()",
  ));
  console.log(`twinBASIC reports ${licence}`);
  if (licence !== 'COMMUNITY EDITION') throw new Error(`Unexpected twinBASIC licence: ${licence}`);

  const report = await client.evaluate(`new Promise((resolve) => {
    const name = Object.keys(fs.tree.rootFolder.entries)[0];
    const file = fs.tree.resolvePath('twinbasic:/' + name + '/Sources/__IMPORT_LOG.md');
    fs.readFile(file, (_encoding, bytes) => resolve(new TextDecoder().decode(new Uint8Array(bytes))));
  })`, { awaitPromise: true });
  writeFileSync(path.join(logDir, 'import-report.md'), report);
  if (!/IMPORT FINISHED WITH 0 ERRORS\/WARNINGS/i.test(report)) {
    throw new Error('twinBASIC reported an incomplete import. See import-report.md.');
  }
  await waitFor('Imported project ready to save', () => client.evaluate(
    "context.projectLoaded.value && /OPERATIONAL/i.test(compilerStatus.textContent)",
  ));

  // Give the normal Save Project command the path its native Save As dialog
  // would return. The save command also flushes the compiler's project data.
  await client.evaluate(`(() => {
    const host = hostAppObject;
    hostAppObject = new Proxy(host, {
      get(target, key) {
        if (key === 'SaveProjectAs') {
          return () => {
            hostAppObject = host;
            return Promise.resolve(${JSON.stringify(project)});
          };
        }
        const method = Reflect.get(target, key);
        return typeof method === 'function' ? method.bind(target) : method;
      }
    });
  })()`);
  await pressKey(client, 's', { ctrl: true });
  await waitFor('Saving the imported .twinproj', async () =>
    existsSync(project) && statSync(project).size > 0 &&
    await client.evaluate(`projectFilePath === ${JSON.stringify(project)} && !projectIsDirty`),
  );
} finally {
  if (client) {
    const lines = await readConsole(client).catch(() => null);
    if (lines) writeFileSync(path.join(logDir, 'import-ide.log'), lines);
    const state = await client.evaluate(`({
      file: projectFilePath,
      loaded: context.projectLoaded.value,
      compiler: compilerStatus.textContent,
      modals: [...document.querySelectorAll('.modalDialogContainer')]
        .filter((element) => element.getBoundingClientRect().width)
        .map((element) => element.innerText)
    })`).catch((failure) => ({ error: failure.message }));
    writeFileSync(path.join(logDir, 'import-state.json'), JSON.stringify(state, null, 2));
    client.close();
  }
  shutdownIde(handle);
}

const tree = path.join(work, 'imported');
unpackProject(project, tree);
const resource = path.join(tree, 'Resources', resourceName);
mkdirSync(path.dirname(resource), { recursive: true });
writeFileSync(resource, mainResource);
packTree(project, tree);
console.log('PhotoDemon.twinproj saved with the original CUSTOM/MAINRES payload.');
