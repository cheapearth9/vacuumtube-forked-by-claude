//android + ios: the app's own player volume (the tv's volume keys still work on top of it). Starts at 100%.
//"Volume Boost" (setting) lets it go up to 2000% by running the video through a Web Audio gain stage.
//upstream's volume-control module (key shortcuts and an on-screen bar) is skipped on android, this is just the setting.

const configManager = require('../../src/preload/config')

module.exports = () => {
    const MAX_BOOST = 2000

    const boostOn = () => configManager.get().volume_boost === true
    const limit = () => (boostOn() ? MAX_BOOST : 100)

    let volume = configManager.get().volume
    if (typeof volume !== 'number' || volume < 0 || volume > limit()) volume = 100

    //boost: video element -> gain node -> speakers. Made lazily, only once something above 100% is asked for
    const routes = new WeakMap()

    function routeFor(video) {
        let route = routes.get(video)
        if (route) return route;

        try {
            const Ctx = window.AudioContext || window.webkitAudioContext
            const ctx = new Ctx()
            const source = ctx.createMediaElementSource(video)
            const gain = ctx.createGain()
            source.connect(gain)
            gain.connect(ctx.destination)

            //two meters, before and after the gain, for the debug line (is any sound passing through the graph at all?)
            const pre = ctx.createAnalyser(), post = ctx.createAnalyser()
            source.connect(pre)
            gain.connect(post)
            route = { ctx, gain, pre, post }
        } catch (e) {
            route = null // not possible for this element (already routed elsewhere, or no Web Audio)
        }

        routes.set(video, route)
        return route;
    }

    let meterTick = 0

    function rms(analyser) {
        const data = new Float32Array(analyser.fftSize)
        analyser.getFloatTimeDomainData(data)
        let sum = 0
        for (const x of data) sum += x * x
        return Math.sqrt(sum / data.length)
    }

    let nativeBoost = false // android: the system's loudness enhancer does the boosting

    function diag(message) {
        try { window.__vtDiag && window.__vtDiag(message) } catch (e) {}
    }

    function apply() {
        if (volume > limit()) volume = limit() // the boost was switched off

        const playerVolume = Math.min(volume, 100)
        const gainValue = Math.max(volume, 100) / 100

        if (window.AndroidBridge && window.AndroidBridge.setBoost) {
            try {
                nativeBoost = !!window.AndroidBridge.setBoost(boostOn() ? volume : 100)
            } catch (e) { nativeBoost = false }
        }

        for (const player of document.querySelectorAll('.html5-video-player')) {
            if (player.setVolume && !(player.getVolume && player.getVolume() === playerVolume)) player.setVolume(playerVolume)

            const video = player.querySelector('video')
            if (!video) continue;

            //only touch the audio graph when boosting (or when it was already made, to bring it back to normal)
            let route = routes.get(video)
            if (!route && volume > 100 && !nativeBoost) {
                route = routeFor(video)
                diag('boost: web audio ' + (route ? 'route made' : 'NOT possible here'))
            }
            if (!route) continue;

            if (route.gain.gain.value !== gainValue) route.gain.gain.value = gainValue
            if (route.ctx.state === 'suspended') route.ctx.resume().catch(() => {})

            if (route.pre && volume > 100 && ++meterTick % 3 === 0) {
                diag(`boost x${gainValue.toFixed(1)}: ctx ${route.ctx.state}, level in ${rms(route.pre).toFixed(4)} out ${rms(route.post).toFixed(4)}, video ${video.paused ? 'paused' : 'playing'} vol ${video.volume.toFixed(2)}${video.muted ? ' muted' : ''}`)
            }
        }
    }

    //youtube resets the volume for every new video, so keep applying it
    setInterval(apply, 1000)

    let toast = null, toastTimer = null

    //a small readout so the keys / buttons give feedback
    function showVolume() {
        if (!toast) {
            toast = document.createElement('div')
            toast.style.cssText = 'position:fixed;left:50%;bottom:8vh;transform:translateX(-50%);z-index:100000;padding:1vh 2vw;border-radius:2vh;background:rgba(0,0,0,0.75);color:#fff;font:600 3vh Roboto,Arial,sans-serif;pointer-events:none;opacity:0;transition:opacity 0.15s'
            document.documentElement.appendChild(toast)
        }
        toast.textContent = `Volume ${volume}%` + (volume > 100 ? ' (boosted)' : '')
        toast.style.opacity = '1'
        clearTimeout(toastTimer)
        toastTimer = setTimeout(() => { toast.style.opacity = '0' }, 1200)
    }

    //5% steps up to 100%, then bigger ones so 2000% is not hundreds of presses away
    function stepSize(from) {
        if (from < 100) return 5;
        if (from < 300) return 25;
        if (from < 1000) return 100;
        return 250;
    }

    window.__vtVolumeStep = (delta) => {
        const up = delta > 0
        const size = up ? stepSize(volume) : stepSize(volume - 1)
        volume = Math.max(0, Math.min(limit(), volume + (up ? size : -size)))
        configManager.set({ volume })
        apply()
        showVolume()
        return volume;
    }

    //for the iOS remote's slider
    window.__vtVolumeSet = (value) => {
        volume = Math.max(0, Math.min(limit(), Math.round(value)))
        configManager.set({ volume })
        apply()
        showVolume()
        return volume;
    }
    window.__vtVolumeGet = () => JSON.stringify({ volume, boost: boostOn() })

    //Q = volume down, E = volume up (not while typing somewhere)
    window.addEventListener('keydown', (e) => {
        if (e.ctrlKey || e.metaKey || e.altKey) return;
        const key = (e.key || '').toLowerCase()
        if (key !== 'q' && key !== 'e') return;

        const active = document.activeElement
        if (active && (/^(input|textarea|select)$/i.test(active.tagName) || active.isContentEditable)) return;

        e.preventDefault()
        e.stopPropagation()
        window.__vtVolumeStep(key === 'e' ? 5 : -5)
    }, true)
}
