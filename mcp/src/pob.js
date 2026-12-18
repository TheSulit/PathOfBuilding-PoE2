// Parent-side handle to the PoB worker: starts it, queues calls, restarts it if it dies.
import { fork } from 'node:child_process';
import path from 'node:path';

const WORKER = path.join(import.meta.dirname, 'worker.js');

export class PoB {
  #child = null;
  #ready = null;
  #pending = new Map();
  #nextId = 1;

  start() {
    if (this.#ready) return this.#ready;
    this.#ready = new Promise((resolve, reject) => {
      const child = fork(WORKER, [], { stdio: ['ignore', 'pipe', 'pipe', 'ipc'] });
      this.#child = child;
      // Keep the MCP stdout clean: everything from PoB goes to our stderr
      child.stdout.on('data', (d) => process.stderr.write(d));
      child.stderr.on('data', (d) => process.stderr.write(d));
      child.on('message', (msg) => {
        if (msg.type === 'ready') resolve();
        else if (msg.type === 'fatal') reject(new Error(msg.error));
        else if (msg.type === 'result') {
          const p = this.#pending.get(msg.id);
          if (p) { this.#pending.delete(msg.id); p.resolve(msg.response); }
        }
      });
      child.on('exit', (code) => {
        const err = new Error(`PoB worker exited (code ${code})`);
        for (const p of this.#pending.values()) p.reject(err);
        this.#pending.clear();
        this.#child = null;
        this.#ready = null;
        reject(err);
      });
    });
    return this.#ready;
  }

  async call(cmd, params = {}) {
    await this.start();
    const id = this.#nextId++;
    return new Promise((resolve, reject) => {
      this.#pending.set(id, { resolve, reject });
      this.#child.send({ type: 'call', id, cmd, params });
    });
  }

  stop() { this.#child?.kill(); }
}
