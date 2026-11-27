const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const vm = require('node:vm');
const { wrapQueueTransfers } = require('../BlissMixerLab/HTML/EN/plugins/BlissMixerLab/material-library-sync.js');

function fixture(mode, result = { result: {} }) {
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    const operations = [];
    const command = async (player, args) => {
        operations.push([player, ...args]);
        if (args[0] === 'blissmixerlab') return { data: { result: {} } };
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[player] } } };
        if (args[0] === 'material-skin-client') {
            libraries[player] = args[2].slice(3);
            return { data: { result: {} } };
        }
        return { data: result };
    };
    const wrapped = wrapQueueTransfers(command, () => true, error => { throw error; });
    return { libraries, operations, run: () => wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:' + mode]) };
}

for (const mode of ['copy', 'move']) {
    test(`${mode} moves the library with the queue after the transfer`, async () => {
        const f = fixture(mode); await f.run();
        assert.deepEqual(f.libraries, { kitchen: 'christmas', living: 'christmas' });
        const transfer = f.operations.findIndex(row => row[1] === 'material-skin');
        const update = f.operations.findIndex(row => row[1] === 'material-skin-client');
        assert.ok(transfer >= 0 && update > transfer);
    });
}

test('swap exchanges both original libraries', async () => {
    const f = fixture('swap'); await f.run();
    assert.deepEqual(f.libraries, { kitchen: 'jazz', living: 'christmas' });
});

test('both players are held before transfer and released after library updates', async () => {
    const f = fixture('swap'); await f.run();
    const hold = f.operations.findIndex(row => row[1] === 'blissmixerlab' && row[2] === 'transfer-hold');
    const transfer = f.operations.findIndex(row => row[1] === 'material-skin');
    const writes = f.operations.map((row, index) => row[1] === 'material-skin-client' ? index : -1).filter(index => index >= 0);
    const release = f.operations.findIndex(row => row[1] === 'blissmixerlab' && row[2] === 'transfer-release');
    assert.ok(hold >= 0 && transfer > hold && writes.every(index => index > hold && index < release));
    assert.ok(writes.some(index => index < transfer) && writes.some(index => index > transfer));
});

test('swap temporarily removes player-library restrictions to preserve queue entries', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    let atSwap;
    const original = async (id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin-client') libraries[id] = args[2].slice(3);
        if (args[0] === 'material-skin') atSwap = { ...libraries };
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, error => { throw error; });
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.deepEqual(atSwap, { kitchen: '-1', living: '-1' });
    assert.deepEqual(libraries, { kitchen: 'jazz', living: 'christmas' });
});

test('swap does not overwrite a library changed while it was preparing', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    let reads = 0, transfers = 0;
    const original = async (id, args) => {
        if (args[0] === 'playerpref') {
            reads++;
            if (reads === 3) libraries.kitchen = 'classical';
            return { data: { result: { _p2: libraries[id] } } };
        }
        if (args[0] === 'material-skin-client') libraries[id] = args[2].slice(3);
        if (args[0] === 'material-skin') transfers++;
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, () => {});
    const result = await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.equal(transfers, 0);
    assert.ok(result.data.result.error);
    assert.deepEqual(libraries, { kitchen: 'classical', living: 'jazz' });
});

test('a partial swap preparation restores the first library and does not transfer', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    let transfers = 0;
    const original = async (id, args) => {
        if (args[0] === 'getstring') return { data: { result: { BLISSMIXERLAB_MATERIAL_TRANSFER_HOLD_FAILED: 'Nicht gestartet' } } };
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin-client') {
            if (id === 'living' && args[2] === 'id:-1') throw new Error('failure');
            libraries[id] = args[2].slice(3);
        }
        if (args[0] === 'material-skin') transfers++;
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, () => {});
    const result = await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.equal(transfers, 0);
    assert.equal(result.data.result.error, 'Nicht gestartet');
    assert.deepEqual(libraries, { kitchen: 'christmas', living: 'jazz' });
});

test('a lost response during swap preparation still restores the affected library', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    let transfers = 0, failed = false;
    const original = async (id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin-client') {
            libraries[id] = args[2].slice(3);
            if (id === 'living' && args[2] === 'id:-1' && !failed) { failed = true; throw new Error('response lost'); }
        }
        if (args[0] === 'material-skin') transfers++;
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, () => {});
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.equal(transfers, 0);
    assert.deepEqual(libraries, { kitchen: 'christmas', living: 'jazz' });
});

test('a failed restoration reports that the transfer was not confirmed successful', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' }, reports = [];
    const original = async (id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin-client') {
            if (id === 'living') throw new Error('prepare failed');
            if (args[2] === 'id:christmas') throw new Error('restore failed');
            libraries[id] = args[2].slice(3);
        }
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, (error, completed) => reports.push([error.message, completed]));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.deepEqual(reports, [['restore failed', false]]);
});

test('failed transfer still releases the player holds', async () => {
    const f = fixture('copy', { result: { error: 'not permitted' } }); await f.run();
    assert.ok(f.operations.some(row => row[1] === 'blissmixerlab' && row[2] === 'transfer-release'));
});

test('a rejected hold leaves the queues untouched and returns a localized error', async () => {
    let transfers = 0;
    const original = async (_id, args) => {
        if (args[0] === 'blissmixerlab') return { data: { error: { message: 'rejected' } } };
        if (args[0] === 'getstring') return { data: { result: { BLISSMIXERLAB_MATERIAL_TRANSFER_HOLD_FAILED: 'Übertragung nicht gestartet' } } };
        if (args[0] === 'material-skin') transfers++;
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, () => assert.fail('unexpected post-transfer warning'));
    const response = await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']);
    assert.equal(transfers, 0);
    assert.equal(response.data.result.error, 'Übertragung nicht gestartet');
});

test('a transport failure releases the holds and propagates the original failure', async () => {
    const calls = [];
    const original = async (_id, args) => {
        calls.push(args[0] === 'blissmixerlab' ? args[1] : args[0]);
        if (args[0] === 'playerpref') return { data: { result: { _p2: 'jazz' } } };
        if (args[0] === 'material-skin') throw new Error('network failure');
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, () => assert.fail('unexpected success warning'));
    await assert.rejects(wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']), /network failure/);
    assert.equal(calls[0], 'transfer-hold');
    assert.equal(calls[calls.length - 1], 'transfer-release');
});

test('a failed transfer never changes either library', async () => {
    const f = fixture('swap', { result: { error: 'not permitted' } }); await f.run();
    assert.deepEqual(f.libraries, { kitchen: 'christmas', living: 'jazz' });
});

test('disabled option leaves the original command untouched', async () => {
    let calls = 0;
    const original = async () => { calls++; return { data: { result: {} } }; };
    const wrapped = wrapQueueTransfers(original, () => false, () => assert.fail('unexpected error'));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.equal(calls, 1);
});

test('a failed library lookup does not block the queue transfer or guess a library', async () => {
    const calls = [], errors = [];
    const original = async (_id, args) => {
        calls.push(args[0]);
        if (args[0] === 'playerpref') throw new Error('lookup failed');
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, error => errors.push(error.message));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']);
    assert.deepEqual(calls, ['blissmixerlab', 'playerpref', 'material-skin', 'blissmixerlab']);
    assert.deepEqual(errors, ['lookup failed']);
});

test('a failed library write is reported without repeating the successful transfer', async () => {
    let transfers = 0; const errors = [];
    const original = async (_id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: 'christmas' } } };
        if (args[0] === 'material-skin') transfers++;
        if (args[0] === 'material-skin-client') throw new Error('write failed');
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, error => errors.push(error.message));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']);
    assert.equal(transfers, 1);
    assert.deepEqual(errors, ['write failed']);
});

test('does not overwrite a library changed by another client during the transfer', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' }, errors = [];
    const original = async (id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin') libraries.living = 'classical';
        if (args[0] === 'material-skin-client') libraries[id] = args[2].slice(3);
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, error => errors.push(error.message));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']);
    assert.deepEqual(libraries, { kitchen: 'christmas', living: 'classical' });
    assert.equal(errors.length, 1);
});

test('does not overwrite a source library changed during the first swap update', async () => {
    const libraries = { kitchen: 'christmas', living: 'jazz' }, errors = [];
    const original = async (id, args) => {
        if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
        if (args[0] === 'material-skin-client') {
            libraries[id] = args[2].slice(3);
            if (id === 'living') libraries.kitchen = 'classical';
        }
        return { data: { result: {} } };
    };
    const wrapped = wrapQueueTransfers(original, () => true, error => errors.push(error.message));
    await wrapped('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.deepEqual(libraries, { kitchen: 'classical', living: 'christmas' });
    assert.equal(errors.length, 1);
});

test('browser installs transfer handling even when library synchronization is disabled', async () => {
    const source = fs.readFileSync(path.join(__dirname, '../BlissMixerLab/HTML/EN/plugins/BlissMixerLab/material-library-sync.js'), 'utf8');
    const libraries = { kitchen: 'christmas', living: 'jazz' };
    const context = {
        window: {}, store: {}, bus: { $store: {}, $emit() {} },
        document: { readyState: 'complete' }, lmsOptions: { setPlayerLibrary: false }, console,
        lmsCommand: async (id, args) => {
            if (args[0] === 'pref') return { data: { result: { _p2: args[1].endsWith('material_transfer_libraries') ? 1 : {} } } };
            if (args[0] === 'playerpref') return { data: { result: { _p2: libraries[id] } } };
            if (args[0] === 'material-skin-client') libraries[id] = args[2].slice(3);
            return { data: { result: {} } };
        },
    };
    vm.runInNewContext(source, context);
    await new Promise(resolve => setImmediate(resolve));
    await context.lmsCommand('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:swap']);
    assert.deepEqual(libraries, { kitchen: 'jazz', living: 'christmas' });
});

test('browser shows the localized warning when a library update fails', async () => {
    const source = fs.readFileSync(path.join(__dirname, '../BlissMixerLab/HTML/EN/plugins/BlissMixerLab/material-library-sync.js'), 'utf8');
    const messages = [];
    const context = {
        window: {}, store: {}, bus: { $store: {}, $emit(...args) { messages.push(args); } },
        document: { readyState: 'complete' }, lmsOptions: { setPlayerLibrary: false }, console: { error() {} },
        lmsCommand: async (_id, args) => {
            if (args[0] === 'pref') return { data: { result: { _p2: args[1].endsWith('material_transfer_libraries') ? 1 : {} } } };
            if (args[0] === 'playerpref') return { data: { result: { _p2: 'jazz' } } };
            if (args[0] === 'material-skin-client') throw new Error('write failed');
            if (args[0] === 'getstring') return { data: { result: { BLISSMIXERLAB_MATERIAL_TRANSFER_FAILED: 'Bibliothek nicht aktualisiert' } } };
            return { data: { result: {} } };
        },
    };
    vm.runInNewContext(source, context);
    await new Promise(resolve => setImmediate(resolve));
    await context.lmsCommand('', ['material-skin', 'transferqueue', 'from:kitchen', 'to:living', 'mode:copy']);
    await new Promise(resolve => setImmediate(resolve));
    assert.equal(messages[0][0], 'showError');
    assert.equal(messages[0][2], 'Bibliothek nicht aktualisiert');
});
