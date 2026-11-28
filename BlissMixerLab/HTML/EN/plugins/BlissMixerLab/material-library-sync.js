(function (root) {
    'use strict';
    async function resolvePlayerLibrary(command, id) {
        const selected = (await command(id, ['playerpref', 'libraryId', '?']))._p2;
        if (selected) return selected;
        return (await command('', ['pref', 'libraryId', '?']))._p2;
    }
    function wrapQueueTransfers(original, enabled, reportError) {
        let queue = Promise.resolve();
        function command(id, args) {
            return original(id, args).then(response => {
                if (!response || !response.data || response.data.error || !response.data.result || response.data.result.error) {
                    throw new Error('Lyrion rejected the library request');
                }
                return response.data.result;
            });
        }
        return function (id, args, ...rest) {
            if (!enabled() || !Array.isArray(args) || args[0] !== 'material-skin' || args[1] !== 'transferqueue') {
                return original(id, args, ...rest);
            }
            const value = key => {
                const item = args.find(x => typeof x === 'string' && x.startsWith(key + ':'));
                return item && item.slice(key.length + 1);
            };
            const from = value('from'), to = value('to'), mode = value('mode');
            if (!from || !to || from === to || !['copy', 'move', 'swap'].includes(mode)) {
                return original(id, args, ...rest);
            }
            const run = async () => {
                const token = 'transfer-' + Date.now().toString(36) + '-' + Math.random().toString(36).slice(2);
                const holdArgs = ['from:' + from, 'to:' + to, 'mode:' + mode, 'token:' + token];
                async function preparationFailure() {
                    const tokenName = 'BLISSMIXERLAB_MATERIAL_TRANSFER_HOLD_FAILED';
                    let message = 'Unable to safely prepare the queue transfer. Please try again.';
                    try { message = (await command('', ['getstring', tokenName]))[tokenName] || message; } catch (_) {}
                    return { data: { result: { error: message } } };
                }
                try {
                    await command('', ['blissmixerlab', 'transfer-hold', ...holdArgs]);
                } catch (error) {
                    return preparationFailure();
                }
                let succeeded = false;
                let fromLibrary, toLibrary;
                const temporarilyUnrestricted = [];
                try {
                    let readError;
                    try {
                        fromLibrary = (await resolvePlayerLibrary(command, from)) || '-1';
                        toLibrary = (await resolvePlayerLibrary(command, to)) || '-1';
                    } catch (error) { readError = error; }
                    if (mode === 'swap') {
                        if (readError) return preparationFailure();
                        try {
                            for (const player of [from, to]) {
                                const current = (await resolvePlayerLibrary(command, player)) || '-1';
                                const expected = player === from ? fromLibrary : toLibrary;
                                if (current !== expected) throw new Error('A player library changed while preparing the queue transfer');
                                temporarilyUnrestricted.push(player);
                                await command(player, ['material-skin-client', 'set-lib', 'id:-1']);
                            }
                        } catch (error) {
                            return preparationFailure();
                        }
                    }
                    const response = await original(id, args, ...rest);
                    if (!response || !response.data || response.data.error || !response.data.result || response.data.result.error) return response;
                    succeeded = true;
                    if (readError) { reportError(readError); return response; }
                    try {
                        const currentFrom = (await resolvePlayerLibrary(command, from)) || '-1';
                        const currentTo = (await resolvePlayerLibrary(command, to)) || '-1';
                        const expectedFrom = mode === 'swap' ? '-1' : fromLibrary;
                        const expectedTo = mode === 'swap' ? '-1' : toLibrary;
                        if (currentFrom !== expectedFrom || currentTo !== expectedTo) {
                            throw new Error('A player library changed during the queue transfer');
                        }
                        await command(to, ['material-skin-client', 'set-lib', 'id:' + fromLibrary]);
                        if (mode === 'swap') {
                            const latestFrom = (await resolvePlayerLibrary(command, from)) || '-1';
                            if (latestFrom !== expectedFrom) throw new Error('A player library changed during the queue transfer');
                            await command(from, ['material-skin-client', 'set-lib', 'id:' + toLibrary]);
                        }
                    } catch (error) { reportError(error); }
                    return response;
                } finally {
                    for (const player of temporarilyUnrestricted) {
                        const desired = succeeded
                            ? (player === from ? toLibrary : fromLibrary)
                            : (player === from ? fromLibrary : toLibrary);
                        try {
                            const current = (await resolvePlayerLibrary(command, player)) || '-1';
                            if (current === '-1' && desired !== '-1') {
                                await command(player, ['material-skin-client', 'set-lib', 'id:' + desired]);
                            }
                        } catch (error) { reportError(error, succeeded); }
                    }
                    try { await command('', ['blissmixerlab', 'transfer-release', ...holdArgs]); }
                    catch (error) {
                        if (succeeded) reportError(error);
                    }
                }
            };
            const result = queue.then(run);
            queue = result.catch(() => {});
            return result;
        };
    }
    function createSynchronizer(env, initial) {
        let config = initial, player = null, generation = 0, applying = false, pending = 0, reading = false;
        let known = null;
        let writeQueue = Promise.resolve();
        const normalize = value => value && value !== '0' ? String(value) : '-1';
        async function read() {
            const id = env.getPlayer(), token = generation;
            if (!config.toBrowser || !env.isCompatible() || !id || pending || reading || !env.isVisible()) return;
            reading = true;
            try {
                const value = normalize(await env.readPlayerLibrary(id));
                if (id !== env.getPlayer() || token !== generation || pending) return;
                known = value;
                if (normalize(env.getBrowsingLibrary()) !== value) {
                    applying = true;
                    try { env.applyBrowsingLibrary(value); } finally { applying = false; }
                }
            } catch (error) { env.reportError(error); }
            finally { reading = false; }
        }
        function playerChanged() { player = env.getPlayer(); known = null; generation++; return read(); }
        function libraryChanged() {
            const id = env.getPlayer(), desired = normalize(env.getBrowsingLibrary());
            if (!config.toPlayer || !env.isCompatible() || applying || !id || id !== player || desired === known) return;
            generation++; known = desired; pending++;
            writeQueue = writeQueue.then(() => config.toPlayer && env.isCompatible() ? env.writePlayerLibrary(id, desired) : undefined)
                .catch(error => { env.reportError(error); known = null; })
                .finally(() => { pending--; });
        }
        function serverChanged(id, value) {
            if (id !== env.getPlayer() || pending || !env.isCompatible()) return;
            if (!value || value === '0') { generation++; read(); return; }
            generation++; known = normalize(value);
            if (config.toBrowser) {
                applying = true;
                try { env.applyBrowsingLibrary(known); } finally { applying = false; }
            }
        }
        return {
            setConfig(next) { config = next || {}; generation++; },
            async start() {
                env.on('playerChanged', playerChanged);
                env.on('libraryChanged', libraryChanged);
                env.on('playerLibraryChanged', serverChanged);
                env.on('reconnect', read);
                env.startTimer(read);
                await playerChanged();
            },
        };
    }
    if (typeof module !== 'undefined' && module.exports) module.exports = { createSynchronizer, resolvePlayerLibrary, wrapQueueTransfers };
    if (typeof window === 'undefined') return;
    async function startBrowser() {
        if (typeof store === 'undefined' || typeof bus === 'undefined' || !bus.$store || lmsOptions.setPlayerLibrary) return;
        try {
            async function command(id, args) {
                const response = await lmsCommand(id, args);
                if (!response || !response.data || response.data.error || !response.data.result) {
                    throw new Error('Lyrion rejected the library synchronization request');
                }
                return response.data.result;
            }
            let config = (await command('', ['pref', 'plugin.blissmixerlab:material_sync_config', '?']))._p2 || {};
            const transferSetting = (await command('', ['pref', 'plugin.blissmixerlab:material_transfer_libraries', '?']))._p2;
            if (transferSetting === 1 || transferSetting === '1' || transferSetting === true) {
                lmsCommand = wrapQueueTransfers(lmsCommand, () => !lmsOptions.setPlayerLibrary, (error, completed) => {
                    console.error('[Bliss Mixer Lab queue library transfer]', error);
                    const token = completed === false ? 'BLISSMIXERLAB_MATERIAL_TRANSFER_RESTORE_FAILED' : 'BLISSMIXERLAB_MATERIAL_TRANSFER_FAILED';
                    const fallback = completed === false
                        ? 'The transfer did not complete normally and a player library could not be restored. Check the queues and libraries.'
                        : 'The queue was transferred, but its player library could not be updated.';
                    command('', ['getstring', token]).then(result => {
                        bus.$emit('showError', undefined, result[token] || fallback);
                    }).catch(() => {
                        bus.$emit('showError', undefined, fallback);
                    });
                });
            }
            if (!config.toPlayer && !config.toBrowser) return;
            function findServer(c) {
                if (!c) return null;
                if (c.$options && c.$options._componentTag === 'lms-server') return c;
                for (const child of c.$children || []) { const found = findServer(child); if (found) return found; }
                return null;
            }
            const server = findServer(app);
            if (!server) throw new Error('Material server component not found');
            const listeners = {};
            const original = server.handlePlayerPrefs;
            server.handlePlayerPrefs = function (id, data) {
                original.call(this, id, data);
                if (data && data[0] === 'prefset' && data[1] === 'server' && data[2] === 'libraryId' && listeners.playerLibraryChanged) listeners.playerLibraryChanged(id, data[3]);
            };
            let sync;
            let checkingConfig = false;
            let homeRefreshTimer;
            const env = {
                getPlayer: () => store.state.player && store.state.player.id,
                getBrowsingLibrary: () => store.state.library,
                isVisible: () => document.visibilityState !== 'hidden',
                isCompatible: () => !lmsOptions.setPlayerLibrary,
                readPlayerLibrary: id => resolvePlayerLibrary(command, id),
                writePlayerLibrary: (id, value) => command(id, ['material-skin-client', 'set-lib', 'id:' + value]),
                applyBrowsingLibrary: value => {
                    const previous = store.state.library;
                    store.commit('setLibrary', value);
                    if (store.state.library !== previous) {
                        const selected = store.state.library;
                        const playerId = store.state.player && store.state.player.id;
                        clearTimeout(homeRefreshTimer);
                        // Material schedules a library-totals query after set-lib.
                        // Avoid immediately starting its expensive home query alongside it.
                        homeRefreshTimer = setTimeout(() => {
                            if (store.state.library === selected && store.state.player && store.state.player.id === playerId) {
                                bus.$emit('refresh-home');
                            }
                        }, 2000);
                    }
                },
                on: (name, fn) => {
                    if (name === 'playerLibraryChanged') listeners[name] = fn;
                    else if (name === 'reconnect') {
                        bus.$on('networkStatus', connected => { if (connected) fn(); });
                        document.addEventListener('visibilitychange', () => { if (document.visibilityState === 'visible') fn(); });
                    } else bus.$on(name, fn);
                },
                startTimer: fn => {
                    const timer = setInterval(async () => {
                    if (document.visibilityState === 'hidden' || checkingConfig) return;
                    checkingConfig = true;
                    try {
                        const next = (await command('', ['pref', 'plugin.blissmixerlab:material_sync_config', '?']))._p2 || {};
                        if (next.toPlayer !== config.toPlayer || next.toBrowser !== config.toBrowser) {
                            config = next;
                            sync.setConfig(config);
                            if (!config.toPlayer && !config.toBrowser) clearInterval(timer);
                        }
                        await fn();
                    } catch (error) {
                        config = {};
                        sync.setConfig(config);
                        env.reportError(error);
                    } finally { checkingConfig = false; }
                    }, 3000);
                },
                reportError: error => console.error('[Bliss Mixer Lab library sync]', error),
            };
            sync = createSynchronizer(env, config);
            await sync.start();
        } catch (error) { console.error('[Bliss Mixer Lab library sync]', error); }
    }
    if (document.readyState === 'loading') document.addEventListener('DOMContentLoaded', startBrowser, { once: true });
    else startBrowser();
}(typeof globalThis !== 'undefined' ? globalThis : this));
