// Dual-track shell: native tools stay the fast path (shell.mjs), and the
// iSH-ARM64 Alpine sandbox is the full Linux compatibility layer. The app
// exposes it on a loopback-only control endpoint (LinuxSandboxStore, port
// 8135); this module is the engine side of that endpoint.
//
// Routing rules (智能路由 / auto):
//   - `linux <command...>` always runs in the sandbox.
//   - Linux-only command names below (apk, gcc, ssh, ...) run in the sandbox
//     automatically, because the native world has no equivalent.
//   - Everything else stays native. When the sandbox is not enabled yet, the
//     command fails with a hint instead of a bare "command not found", so the
//     user (and the agent) know the one tap that fixes it.
import path from 'node:path';

const ENDPOINT = 'http://127.0.0.1:8135';

/** Commands that only exist in the Linux sandbox. Keep this list to names the
 * native world does not provide; registering a duplicate would shadow it. */
export const LINUX_ONLY_COMMANDS = [
  'apk', 'apt', 'apt-get', 'dpkg', 'busybox',
  'gcc', 'g++', 'make', 'cmake',
  'ssh', 'scp', 'sftp',
  'rustc', 'cargo', 'musl-gcc', 'objdump', 'readelf',
];

async function control(pathname, body, timeoutMs) {
  const response = await fetch(`${ENDPOINT}${pathname}`, {
    method: body === undefined ? 'GET' : 'POST',
    headers: body === undefined ? {} : { 'Content-Type': 'application/json' },
    body: body === undefined ? undefined : JSON.stringify(body),
    signal: AbortSignal.timeout(timeoutMs),
  });
  const text = await response.text();
  let json = {};
  try { json = JSON.parse(text); } catch { /* keep {} */ }
  return { status: response.status, json, text };
}

/** Sandbox status, or null when the control endpoint is not up (not enabled). */
export async function linuxStatus() {
  try {
    const { status, json } = await control('/status', undefined, 1500);
    return status === 200 ? json : null;
  } catch {
    return null;
  }
}

function quote(arg) {
  return `'${String(arg).replaceAll("'", `'\\''`)}'`;
}

/**
 * Run one command line in the sandbox. `cwd` is an engine path (/home/dsh/…);
 * the app bind-mounts the engine home at /home/dsh in the guest, so the same
 * path works on both sides.
 */
export async function linuxExec(command, { cwd = '/home/dsh', env = {}, timeout = 120 } = {}) {
  let result;
  try {
    result = await control('/exec', { command, cwd, env, timeout }, (timeout + 10) * 1000);
  } catch (error) {
    return {
      stdout: '',
      stderr: `linux: 沙箱控制端口无响应（${error?.message ?? error}）。` +
        '在终端顶部或「设置 → 终端与沙箱」启用 Linux 沙箱后重试。\n',
      exitCode: 127,
    };
  }
  if (result.status !== 200) {
    return {
      stdout: '',
      stderr: `linux: ${result.json.error ?? `HTTP ${result.status}`}。` +
        '在终端顶部或「设置 → 终端与沙箱」启用 Linux 沙箱后重试。\n',
      exitCode: 127,
    };
  }
  return {
    stdout: result.json.stdout ?? '',
    stderr: result.json.stderr ?? '',
    exitCode: result.json.exitCode ?? 1,
  };
}

function stdinText(ctx, decode) {
  try { return decode(ctx.stdin ?? ''); } catch { return ''; }
}

/** The `linux` command plus one shim per Linux-only name. */
export function linuxShellCommands(defineCommand, decode) {
  const run = (command, ctx) => linuxExec(command, {
    cwd: path.resolve('/', ctx.cwd ?? '/home/dsh'),
    env: ctx.exportedEnv ?? Object.fromEntries(ctx.env ?? []),
  }).then((result) => {
    // Piped input cannot stream into the guest yet; say so instead of dropping it.
    const input = stdinText(ctx, decode);
    if (input) {
      result.stderr += 'linux: 管道输入暂不支持，输入已被忽略；请改用文件或参数。\n';
    }
    return result;
  });

  const linux = defineCommand('linux', async (args, ctx) => {
    if (args[0] === '--status' || args.length === 0) {
      const status = await linuxStatus();
      if (!status) {
        return {
          stdout: '',
          stderr: 'Linux 沙箱未启用。在终端顶部点状态胶囊，或到「设置 → 终端与沙箱」启用。\n',
          exitCode: 1,
        };
      }
      return {
        stdout: `Linux 沙箱：${status.phase}（${status.version}，偏好 ${status.preference}，占用 ${status.diskUsage} 字节）\n`,
        stderr: '',
        exitCode: status.ready ? 0 : 1,
      };
    }
    if (args[0] === '--') args = args.slice(1);
    // `linux -c 'script'` and `linux script words…` both work.
    const command = args[0] === '-c' ? (args[1] ?? '') : args.map(quote).join(' ');
    return run(command, ctx);
  });

  const shims = LINUX_ONLY_COMMANDS.map((name) =>
    defineCommand(name, (args, ctx) => run([name, ...args].map(quote).join(' '), ctx)));

  return [linux, ...shims];
}
