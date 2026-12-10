// Import this module from a Node test using await import(process.env.SIMGRID_TEST_DRIVER).
import { spawn } from 'node:child_process';
import { setTimeout as sleep } from 'node:timers/promises';

const device = process.env.SIM_USE_DEVICE;
if (!device) throw new Error('Run this test through SimGrid with an explicit device.');

function run(args, input) {
  return new Promise((resolve, reject) => {
    const proc = spawn('sim-use', [...args, '--device', device], { timeout: 45000 });
    let output = '', error = '';
    proc.stdout.on('data', chunk => { output += chunk; });
    proc.stderr.on('data', chunk => { error += chunk; });
    proc.on('error', reject);
    proc.stdin.on('error', reject);
    proc.on('close', code => code === 0 ? resolve(output) : reject(new Error(error || output || 'sim-use failed')));
    proc.stdin.end(input);
  });
}
export const screen = {
  tap: label => run(['tap', '--label', label]),
  tapId: id => run(['tap', '--id', id]),
  type: text => run(['type', '--stdin'], text),
  screenshot: path => run(['screenshot', '--output', path]),
  async entries() { return JSON.parse(await run(['ui', '--json', '--no-raw'])).data.entries; },
  async waitFor(label, timeout = 10000) {
    const end = Date.now() + timeout;
    do {
      if ((await this.entries()).some(entry => entry.label === label || entry.value === label)) return;
      if (Date.now() >= end) throw new Error('Missing UI element: ' + label);
      await sleep(300);
    } while (true);
  }
};
