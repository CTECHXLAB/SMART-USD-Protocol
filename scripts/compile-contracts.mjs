import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';

const require = createRequire(import.meta.url);
const solc = require('solc');

const ROOT = process.cwd();
const CONTRACTS_DIR = path.join(ROOT, 'contracts');
const ARTIFACTS_DIR = path.join(ROOT, 'artifacts');

function collectSolFiles(dir, baseDir = dir) {
  const results = {};
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) {
      Object.assign(results, collectSolFiles(full, baseDir));
    } else if (entry.isFile() && entry.name.endsWith('.sol')) {
      const rel = path.relative(baseDir, full).replace(/\\/g, '/');
      results[rel] = { content: fs.readFileSync(full, 'utf8') };
    }
  }
  return results;
}

function findImport(importPath) {
  const candidates = [
    path.join(CONTRACTS_DIR, importPath),
    path.join(ROOT, 'node_modules', importPath),
  ];
  for (const candidate of candidates) {
    if (fs.existsSync(candidate) && fs.statSync(candidate).isFile()) {
      return { contents: fs.readFileSync(candidate, 'utf8') };
    }
  }
  return { error: `File not found: ${importPath}` };
}

export function compileContracts() {
  const sources = collectSolFiles(CONTRACTS_DIR);
  const input = {
    language: 'Solidity',
    sources,
    settings: {
      optimizer: { enabled: true, runs: 200 },
      outputSelection: {
        '*': {
          '*': ['abi', 'evm.bytecode.object', 'evm.deployedBytecode.object', 'metadata'],
        },
      },
    },
  };

  const output = JSON.parse(solc.compile(JSON.stringify(input), { import: findImport }));

  const errors = output.errors || [];
  const fatal = errors.filter((e) => e.severity === 'error');
  const warnings = errors.filter((e) => e.severity !== 'error');

  if (warnings.length > 0) {
    console.warn(`Solidity compiler warnings (${warnings.length}):`);
    for (const w of warnings) console.warn('  -', w.formattedMessage?.trim() || w.message);
  }

  if (fatal.length > 0) {
    for (const err of fatal) console.error(err.formattedMessage || err.message);
    throw new Error(`Solidity compilation failed with ${fatal.length} error(s).`);
  }

  const contracts = {};
  for (const [sourceName, fileContracts] of Object.entries(output.contracts || {})) {
    for (const [contractName, artifact] of Object.entries(fileContracts)) {
      contracts[contractName] = {
        sourceName,
        contractName,
        abi: artifact.abi,
        bytecode: '0x' + artifact.evm.bytecode.object,
        deployedBytecodeSize: artifact.evm.deployedBytecode.object.length / 2,
      };
    }
  }

  fs.mkdirSync(ARTIFACTS_DIR, { recursive: true });
  const manifest = {
    compilerVersion: solc.version(),
    compiledAt: new Date().toISOString(),
    contracts,
  };
  fs.writeFileSync(path.join(ARTIFACTS_DIR, 'contracts.json'), JSON.stringify(manifest, null, 2));
  return manifest;
}

if (import.meta.url === `file://${process.argv[1]}`) {
  const manifest = compileContracts();
  const names = Object.keys(manifest.contracts);
  console.log(`Compiled ${names.length} contracts with solc ${manifest.compilerVersion}:`);
  for (const name of names) {
    const c = manifest.contracts[name];
    console.log(`  - ${name} (${c.sourceName}): ${c.deployedBytecodeSize} bytes`);
  }
}
