/* ---------------------------------------------------------------------------
   aniGamerPlus+ — watch page
   A custom player (control bar, nested settings menu, danmaku overlay, HUD)
   plus the page around it: title bar, episode grid, info card, danmaku list
   and the library rails underneath.
   --------------------------------------------------------------------------- */
'use strict';

var AGP = window.AGP;
var dashboardApi = window.dashboardApi || {};

/* A guest capability accompanies only this episode's local viewing requests. */
var activityWatchParams = new URLSearchParams(window.location.search);
var activityWatchGrant = activityWatchParams.get('ag');
function activityWatchUrl(value) {
    if (!activityWatchGrant) { return value; }
    var url = new URL(value, window.location.href);
    if (url.origin !== window.location.origin) { return value; }
    var path = url.pathname.replace(/^\/\.proxy(?=\/)/, '');
    if (!/^\/(?:video_list\.json|watch\/series\.json|watch\/skip\.json|thumbnail\.webp|get_video\.mp4|get_danmu\.ass|hls\/(?:status\.json|playlist\.m3u8)|stream\/(?:sources\.json|playlist\.m3u8))$/.test(path)) {
        return value;
    }
    url.searchParams.set('ag', activityWatchGrant);
    if (!url.searchParams.has('id')) { url.searchParams.set('id', activityWatchParams.get('id') || ''); }
    return url.href;
}

/* The iOS shell injects this before any page script runs. Where it exists, the
   two levels a browser refuses to hand over — the device's screen brightness
   and the system output volume — are the system's own, so the player drives
   them directly instead of dimming an overlay and apologising for the volume. */
var NATIVE = (window.AgpNative && window.AgpNative.version >= 1) ? window.AgpNative : null;
var BRIGHTNESS_LABEL = NATIVE ? '螢幕亮度' : '畫面亮度';

var PLAYBACK_RATES = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2];
var DANMAKU_OPACITIES = [100, 75, 50, 25];
var BRIGHTNESS_LEVELS = [100, 80, 60, 40, 20];
var DANMAKU_AREAS = [
    { value: '100', label: '全畫面' },
    { value: '75', label: '上方 3/4' },
    { value: '50', label: '上半部' },
    { value: '25', label: '頂端 1/4' }
];
var ASPECT_MODES = [
    { key: 'contain', label: '原始比例' },
    { key: 'cover', label: '裁切填滿' },
    { key: 'fill', label: '完整填滿' }
];
var OPENING_SKIP_MODES = [
    { value: 'aniskip-first', label: '片頭資料庫優先' },
    { value: 'danmaku-first', label: '彈幕優先' },
    { value: 'aniskip-only', label: '只用 AniSkip' },
    { value: 'danmaku-only', label: '只用彈幕' },
    { value: 'off', label: '關閉' }
];
var TOUCH_PLAYER_QUERY = '(hover: none) and (pointer: coarse)';
var SKIP_SECONDS = 10;
var GESTURE_LOCK_PX = 12;          /* travel before an axis is committed */
var GESTURE_SEEK_SPAN = 120;       /* seconds represented by a full-width drag */
var DOUBLE_TAP_MS = 280;
var MIN_BRIGHTNESS = 0.2;
var CONTROLS_IDLE_MS = 2600;
var TOUCH_CONTROLS_IDLE_MS = 8000;   /* a mouse re-summons the bar by moving;
                                        a finger has to be lifted and tapped */
var NEXT_EPISODE_COUNTDOWN = 8;
/* Keys a page needs to scroll itself; the player only claims them when it is
   the thing being used. */
var PAGE_SCROLL_KEYS = [' ', 'ArrowUp', 'ArrowDown', 'Home', 'End'];

var SHORTCUTS = [
    { keys: ['Space', 'K'], label: '播放 / 暫停' },
    { keys: ['←', '→'], label: '倒退 / 快進 5 秒' },
    { keys: ['J', 'L'], label: '倒退 / 快進 10 秒' },
    { keys: ['↑', '↓'], label: '音量 +5% / -5%' },
    { keys: ['M'], label: '靜音' },
    { keys: ['F'], label: '全螢幕' },
    { keys: ['D'], label: '彈幕開關' },
    { keys: ['I'], label: '子母畫面' },
    { keys: ['<', '>'], label: '播放速度' },
    { keys: ['Home', 'End'], label: '跳到開頭 / 結尾' },
    { keys: ['?'], label: '這份清單' }
];

/* --- storage ------------------------------------------------------------- */

function readStore(key, fallback) {
    try {
        var value = window.localStorage.getItem(key);
        return value === null ? fallback : value;
    } catch (error) {
        return fallback;
    }
}

function writeStore(key, value) {
    try {
        window.localStorage.setItem(key, String(value));
    } catch (error) { /* private mode */ }
}

/* --- data ---------------------------------------------------------------- */

function isLoggedIn() {
    return dashboardApi.isLoggedIn ? dashboardApi.isLoggedIn() : false;
}

function getWatchBootstrap() {
    var bootstrap = window.__AGP_WATCH_BOOTSTRAP__;
    if (bootstrap && typeof bootstrap === 'object') {
        return bootstrap;
    }
    var element = document.getElementById('agp-watch-bootstrap');
    if (element) {
        try {
            bootstrap = JSON.parse(element.textContent || '{}');
            window.__AGP_WATCH_BOOTSTRAP__ = bootstrap;
            return bootstrap;
        } catch (error) {
            console.warn('Failed to parse watch bootstrap:', error);
        }
    }
    return {};
}

function getBootstrappedVideoData(sn) {
    var videoData = getWatchBootstrap().initialVideoData;
    return videoData && String(videoData.sn) === String(sn) ? videoData : null;
}

function getBootstrappedSeries(sn) {
    var bootstrap = getWatchBootstrap();
    if (getBootstrappedVideoData(sn) && Array.isArray(bootstrap.initialVideoSeries) &&
        bootstrap.initialVideoSeries.length) {
        return bootstrap.initialVideoSeries;
    }
    return [];
}

function getBootstrappedResumeTime(sn) {
    var bootstrap = getWatchBootstrap();
    if (String(bootstrap.requestedVideoId || '') !== String(sn)) { return null; }
    var resumeTime = Number(bootstrap.resumeTime);
    return isFinite(resumeTime) ? resumeTime : null;
}

async function getTime(sn) {
    if (window.AgpActivityPlayer) { return 0; }
    var bootstrapped = getBootstrappedResumeTime(sn);
    if (bootstrapped !== null) { return bootstrapped; }
    if (!isLoggedIn()) { return 0; }
    try {
        var response = await fetch('./watch/time?sn=' + encodeURIComponent(sn) + '&type=get');
        var data = await response.json();
        if (data.ended) { return 0; }
        return Number(data.time) || 0;
    } catch (error) {
        return 0;
    }
}

async function getAllTimes() {
    if (!isLoggedIn()) { return {}; }
    try {
        var response = await fetch('./watch/time?type=get');
        var data = await response.json();
        return data && typeof data === 'object' ? data : {};
    } catch (error) {
        return {};
    }
}

var lastSetTime = 0;

/* Which episode the throttle belongs to. Two things made the ten seconds a
   trap: it was measured from the last *write* rather than the last *position*,
   and it carried across episodes -- watching eight seconds of episode 5 and
   then switching to 6 meant neither one was ever recorded. Reset on every
   episode change so a new episode starts its own window. */
var lastSetSn = '';

function resetSetTime(sn) {
    if (String(sn) === lastSetSn) { return; }
    lastSetSn = String(sn);
    lastSetTime = 0;
}

/* The duration rides along so the home page can draw a real progress bar
   instead of guessing against a nominal episode length. */
async function setTime(sn, time, ended, duration, force) {
    var now = Date.now();
    if (force) { lastSetSn = String(sn); }
    if (!force && now - lastSetTime < 10000) { return; }
    lastSetTime = now;
    if (!isLoggedIn()) { return; }
    var query = './watch/time?type=set&sn=' + encodeURIComponent(sn);
    if (duration) { query += '&duration=' + Math.round(duration); }
    query += ended ? '&time=0&ended=true' : '&time=' + Math.round(time);
    try {
        await fetch(query, window.AgpActivityPlayer ? { headers: { 'X-Activity-Playback': '1' } } : {});
    } catch (error) { /* a lost position is not worth interrupting playback */ }
}

/* Leaving the page is the one moment the position must not be lost: everything
   watched since the last ten-second write is otherwise gone. beforeunload is
   unreliable on mobile Safari and does not fire when the page is put into the
   back/forward cache at all, so pagehide and a hidden visibilitychange carry
   the same write. setTime() is idempotent, so firing all three is harmless. */
function flushTimeOnLeave(player) {
    var video = player && player.video;
    if (!video || !player.videoData) { return; }
    if (!(video.currentTime > 0) || video.ended) { return; }
    setTime(player.videoData.sn, video.currentTime, false,
        player.playableDuration ? player.playableDuration() : video.duration, true);
}

var videoListCache = null;

async function getVideoList() {
    if (videoListCache) { return videoListCache; }
    try {
        var response = await fetch(activityWatchUrl('./video_list.json'));
        videoListCache = await response.json();
    } catch (error) {
        console.error('無法載入影片清單：', error);
        videoListCache = { videos: [] };
    }
    return videoListCache;
}

async function fetchVideoData(sn) {
    var bootstrapped = getBootstrappedVideoData(sn);
    if (bootstrapped) { return bootstrapped; }
    var list = await getVideoList();
    var videos = Array.isArray(list.videos) ? list.videos : [];
    return videos.filter(function (video) { return String(video.sn) === String(sn); })[0] || null;
}

async function getVideoSeries(video) {
    var bootstrapped = getBootstrappedSeries(video.sn);
    if (bootstrapped.length) { return bootstrapped; }
    var list = await getVideoList();
    var series = (list.videos || []).filter(function (candidate) {
        return candidate.anime_name === video.anime_name;
    });
    /* 還在下載的集數不在片庫裡, 同一部也可能一集都還沒下完. 至少要有自己, 否則
       集數列跟資訊卡會擺出「共 0 集」 */
    return series.length ? series : [video];
}


/* 官方那份作品資料: 封面、簡介, 以及整部作品的集數表.

   片庫只知道下載過的那幾集. 靠它撐起來的資訊卡只能自己編一段介紹, 集數列也只有
   手上那幾集 —— 邊看邊下載進來的人看到的就是「共 1 集」. 查不到就回 null, 本機
   片庫本來就收得下不是動畫瘋來的東西 */
async function fetchSeriesInfo(sn) {
    try {
        var response = await fetch(activityWatchUrl('./watch/series.json?id=' + encodeURIComponent(sn)));
        if (!response.ok) { return null; }
        var data = await response.json();
        return data && data.groups && data.groups.length ? data : null;
    } catch (error) {
        return null;
    }
}


/* 官方的集數表攤成播放頁認得的形狀: sn / episode / resolution 跟 video_list.json
   那邊一樣, 集數列跟 watchUrl() 就不必分辨手上這筆是哪裡來的 */
function officialEpisode(info, sn) {
    /* 邊看邊下載進來的那一集, 片庫還沒有檔, video.episode 是空的 —— 集數
       只有官方那張表知道 */
    var groups = (info && info.groups) || [];
    for (var g = 0; g < groups.length; g += 1) {
        var episodes = groups[g].episodes || [];
        for (var e = 0; e < episodes.length; e += 1) {
            if (String(episodes[e].videoSn) === String(sn)) { return episodes[e]; }
        }
    }
    return null;
}


function seriesName(info, video) {
    return (info && info.title) || video.anime_name;
}


function hereLabel(info, video) {
    var here = officialEpisode(info, video.sn);
    return here ? episodeLabel({episode: here.episode}) : episodeLabel(video);
}


function officialGroups(info, video) {
    return (info && info.groups ? info.groups : []).map(function (group) {
        return {
            name: group.name || '',
            episodes: (group.episodes || []).map(function (episode) {
                return {
                    sn: String(episode.videoSn),
                    episode: episode.episode,
                    resolution: episode.resolution || 0,
                    local: !!episode.local,
                    anime_name: (info && info.title) || video.anime_name,
                    title: (info && info.title) || video.anime_name
                };
            })
        };
    }).filter(function (group) { return group.episodes.length; });
}


function countEpisodes(groups) {
    return groups.reduce(function (sum, group) { return sum + group.episodes.length; }, 0);
}


/* 剛按下下載的集數還沒有進度紀錄, 伺服器產 bootstrap 的時候認不出來. 問一下串流
   狀態, 真的在下載就帶著 streaming=1 重整一次 —— 片名跟集數只有伺服器那邊查得到
   (走的是官方資訊的落盤快取), 在前端捏一個「下載中」的假標題比較難看 */
async function reloadIfStreaming(sn) {
    var params = new URLSearchParams(window.location.search);
    if (params.get('streaming')) { return false; }  /* 試過了, 別無限重整 */
    try {
        var response = await fetch(activityWatchUrl('./hls/status.json?id=' + encodeURIComponent(sn)));
        var data = await response.json();
        if (!data || data.mode === 'none' || data.mode === 'file') { return false; }
    } catch (error) {
        return false;
    }
    params.set('streaming', '1');
    window.location.replace('./watch?' + params.toString());
    return true;
}

function episodeNumber(video) {
    var value = parseFloat(video && video.episode);
    return isNaN(value) ? 0 : value;
}

/* Bahamut SNs are not MAL IDs. Match the Chinese series title at Bangumi,
   verify its original title/year at AniList or Jikan, then query AniSkip
   with AnimeSkip as a fallback. */
var openingCharactersPromise = null;
var openingMalIds = new Map();
var openingAnimeShows = new Map();
async function openingJson(url, options, timeout) {
    var controller = new AbortController();
    var timer = setTimeout(function () { controller.abort(); }, timeout || 8000);
    try {
        var response = await fetch(activityWatchUrl(url), Object.assign({}, options, { signal: controller.signal }));
        if (!response.ok) { var error = new Error('Opening API ' + response.status); error.status = response.status; throw error; }
        return await response.json();
    } finally { clearTimeout(timer); }
}
function openingCharacters() {
    if (!openingCharactersPromise) {
        openingCharactersPromise = fetch('./static/data/opening_t2s.json?v=1')
            .then(function (response) {
                if (!response.ok) { throw new Error('title map ' + response.status); }
                return response.json();
            }).catch(function (error) {
                openingCharactersPromise = null;
                throw error;
            });
    }
    return openingCharactersPromise;
}
function openingPlain(value, chars) {
    return Array.from(String(value || '').toLowerCase().replace(/[^\p{L}\p{N}]/gu, ''))
        .map(function (char) { return chars[char] || char; }).join('');
}
function openingSeason(value) {
    var match = String(value || '').match(/第\s*([一二三四五六七八九十\d]+)\s*季/);
    var numbers = { 一: '1', 二: '2', 三: '3', 四: '4', 五: '5', 六: '6',
        七: '7', 八: '8', 九: '9', 十: '10' };
    return match ? (numbers[match[1]] || match[1]) : '';
}
function openingSimilarity(left, right) {
    if (left === right) { return 1; }
    var a = Array.from(left), b = Array.from(right);
    if (!a.length || !b.length) { return 0; }
    var previous = Array.from({ length: b.length + 1 }, function (_, i) { return i; });
    for (var i = 1; i <= a.length; i += 1) {
        var next = [i];
        for (var j = 1; j <= b.length; j += 1) {
            next[j] = Math.min(next[j - 1] + 1, previous[j] + 1,
                previous[j - 1] + (a[i - 1] === b[j - 1] ? 0 : 1));
        }
        previous = next;
    }
    return 1 - previous[b.length] / Math.max(a.length, b.length);
}
function openingSubjectScore(title, subject, chars) {
    var candidates = [subject.name_cn, subject.name];
    (subject.infobox || []).forEach(function (item) {
        if (['别名', '別名', '中文名'].indexOf(item.key) < 0) { return; }
        if (Array.isArray(item.value)) {
            item.value.forEach(function (alias) { candidates.push(alias && alias.v); });
        } else { candidates.push(item.value); }
    });
    var wantedSeason = openingSeason(title);
    var left = openingPlain(title.replace(/第\s*[一二三四五六七八九十\d]+\s*季/g, ''), chars);
    return candidates.reduce(function (best, candidate) {
        if (!candidate || openingSeason(candidate) !== wantedSeason) { return best; }
        var right = openingPlain(String(candidate).replace(/第\s*[一二三四五六七八九十\d]+\s*季/g, ''), chars);
        return Math.max(best, openingSimilarity(left, right));
    }, 0);
}
function openingYear(value) {
    var match = String(value || '').match(/^\s*(\d{4})/);
    return match ? match[1] : '';
}
function openingEpisode(value) {
    var match = String(value || '').match(/^\s*(?:第\s*)?(\d{1,3})(?:\s*集)?\s*$/);
    var number = match ? Number(match[1]) : 0;
    return number >= 1 && number <= 999 ? number : 0;
}
async function openingMalId(title, seasonStart) {
    var key = title + '\0' + seasonStart;
    if (openingMalIds.has(key)) { return openingMalIds.get(key); }
    var work = (async function () {
        var chars = await openingCharacters();
        var data = await openingJson('https://api.bgm.tv/v0/search/subjects', {
            method: 'POST', headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
                keyword: Array.from(title).map(function (ch) { return chars[ch] || ch; }).join(''),
                filter: { type: [2] }, limit: 20
            })
        });
        var scored = (data.data || []).map(function (row) {
            return { row: row, score: openingSubjectScore(title, row, chars) };
        }).sort(function (a, b) { return b.score - a.score; });
        if (!scored.length || scored[0].score < 0.84 ||
            (scored.length > 1 && scored[0].score - scored[1].score < 0.06)) { return null; }
        var subject = scored[0].row;
        var original = subject.name;
        var year = openingYear(subject.date);
        if (!original || (year && openingYear(seasonStart) && year !== openingYear(seasonStart))) {
            return null;
        }
        var failure, media = [];
        try {
        data = await openingJson('https://graphql.anilist.co', {
            method: 'POST', headers: { 'Content-Type': 'application/json' },
            body: JSON.stringify({
                query: 'query($s:String){Page(perPage:10){media(search:$s,type:ANIME){id idMal episodes title{native romaji english} startDate{year}}}}',
                variables: { s: original }
            })
        });
        media = (((data || {}).data || {}).Page || {}).media || [];
        } catch (error) { failure = error; }
        function match(rows) { return rows.filter(function (row) {
            return Number.isInteger(row.idMal) && row.idMal > 0 &&
                openingPlain((row.title || {}).native, chars) === openingPlain(original, chars) &&
                (!year || String((row.startDate || {}).year) === year);
        }); }
        var matches = match(media);
        if (!matches.length) {
            try {
                data = await openingJson('https://api.jikan.moe/v4/anime?q=' + encodeURIComponent(original) + '&limit=25');
                media = (data.data || []).map(function (row) {
                    var aired = new Date((row.aired || {}).from || '');
                    return { idMal: row.mal_id, episodes: row.episodes,
                        title: { native: row.title_japanese, romaji: row.title, english: row.title_english },
                        startDate: { year: aired.getUTCFullYear() } };
                });
                matches = match(media);
            } catch (error) { throw failure || error; }
            if (!matches.length && failure) { throw failure; }
        }
        return matches.length === 1 ? matches[0] : null;
    }());
    openingMalIds.set(key, work);
    try { return await work; } catch (error) { openingMalIds.delete(key); throw error; }
}
async function serverOpeningSkip(sn, duration, animeSkipFallback) {
    // Discord only allows same-origin connections. The server resolves all of
    // Bangumi, AniList/Jikan and AniSkip/AnimeSkip behind this episode-scoped API.
    var data = await openingJson('./watch/skip.json?id=' + encodeURIComponent(sn) +
        '&duration=' + Math.round(duration) + '&anime_skip_fallback=' + (animeSkipFallback ? '1' : '0'), null, 45000);
    var interval = data && data.interval;
    if (!Array.isArray(interval) || interval.length !== 2 ||
        !Number.isFinite(interval[0]) || !Number.isFinite(interval[1]) ||
        interval[0] < 0 || interval[1] - interval[0] < 40 || interval[1] - interval[0] > 210 ||
        interval[1] > duration - 300 ||
        (data.source !== 'AniSkip' && (data.source !== 'AnimeSkip' || !animeSkipFallback))) { return null; }
    return { start: interval[0], end: interval[1], source: data.source };
}

async function clientOpeningSkip(title, seasonStart, episode, duration, animeSkipFallback) {
    var number = openingEpisode(episode);
    if (!title || !number || !isFinite(duration) || duration < 600 || duration > 7200) {
        return null;
    }
    var series = await openingMalId(title, seasonStart);
    if (!series || (Number.isInteger(series.episodes) && number > series.episodes)) { return null; }
    var failure;
    try {
        var interval = await openingAniSkip(series.idMal, number, duration);
        if (interval) { return { start: interval[0], end: interval[1], source: 'AniSkip' }; }
    } catch (error) { failure = error; }
    if (animeSkipFallback !== false) {
        try {
            interval = await openingAnimeSkip(series, number, duration);
            if (interval) { return { start: interval[0], end: interval[1], source: 'AnimeSkip' }; }
        } catch (error) { failure = failure || error; }
    }
    if (failure) { throw failure; }
    return null;
}
async function openingAniSkip(malId, number, duration) {
    var url = 'https://api.aniskip.com/v2/skip-times/' + malId + '/' + number +
        '?types=op&episodeLength=' + Math.round(duration);
    var payload;
    try { payload = await openingJson(url); }
    catch (error) { if (error.status === 404) { return null; } throw error; }
    if (!payload.found || !Array.isArray(payload.results)) { return null; }
    var valid = payload.results.filter(function (row) {
        if (!row || row.skipType !== 'op' || !row.interval) { return false; }
        var start = Number(row.interval.startTime), end = Number(row.interval.endTime);
        var length = row.episodeLength == null ? duration : Number(row.episodeLength);
        return isFinite(start) && isFinite(end) && isFinite(length) &&
            start >= 0 && end > start &&
            end - start >= 40 && end - start <= 210 && end <= duration - 300 &&
            Math.abs(length - duration) <= Math.max(60, duration * .1);
    }).sort(function (a, b) {
        return (b.interval.endTime - b.interval.startTime) -
            (a.interval.endTime - a.interval.startTime);
    });
    return valid.length ? [Number(valid[0].interval.startTime),
        Number(valid[0].interval.endTime)] : null;
}

async function openingAnimeSkip(series, number, duration) {
    var chars = await openingCharacters(), titles = series.title || {};
    var id = Number.isInteger(series.id) && series.id > 0 ? series.id : null;
    var search = titles.english || titles.romaji || titles.native || '';
    if (!id && !search) { return null; }
    var key = id ? 'id:' + id : 'title:' + search;
    if (!openingAnimeShows.has(key)) {
        var work = openingJson('https://api.anime-skip.com/graphql', {
            method: 'POST', headers: { 'Content-Type': 'application/json',
                // Official shared public client, documented by AnimeSkip.
                'X-Client-ID': 'ZGfO0sMF3eCwLYf8yMSCJjlynwNGRXWE' },
            body: JSON.stringify({ query: id
                ? 'query($id:String!){shows:findShowsByExternalId(service:ANILIST,serviceId:$id){id name originalName episodes{season number baseDuration timestamps{at type{name}}}}}'
                : 'query($search:String!){shows:searchShows(search:$search,limit:10){id name originalName episodes{season number baseDuration timestamps{at type{name}}}}}',
                variables: id ? { id: String(id) } : { search: search } })
        }).then(function (data) {
            if (data.errors && data.errors.length) { throw new Error('AnimeSkip query failed'); }
            return (data.data || {}).shows || [];
        }).catch(function (error) {
            openingAnimeShows.delete(key);
            if (error.status === 404) { return []; } throw error;
        });
        openingAnimeShows.set(key, work);
    }
    var shows = await openingAnimeShows.get(key);
    if (!id) {
        var names = Object.values(titles).map(function (name) { return openingPlain(name, chars); }).filter(Boolean);
        shows = shows.filter(function (row) { return names.includes(openingPlain(row.name, chars)) || names.includes(openingPlain(row.originalName, chars)); });
    }
    if (shows.length !== 1 || !Array.isArray(shows[0].episodes)) { return null; }
    var episodes = shows[0].episodes;
    var seasons = new Set(episodes.map(function (row) { return String(row.season == null ? '1' : row.season).trim(); }));
    if (seasons.size !== 1 || !/^\d+$/.test(Array.from(seasons)[0])) { return null; }
    var valid = [];
    episodes.forEach(function (row) {
        var length = row.baseDuration;
        if (openingEpisode(String(row.number)) !== number || typeof length !== 'number' || !isFinite(length) || Math.abs(length - duration) > 5 || !Array.isArray(row.timestamps)) { return; }
        var stamps = row.timestamps.filter(function (stamp) { return typeof stamp.at === 'number' && isFinite(stamp.at) && stamp.at >= 0 && stamp.at <= length; }).sort(function (a, b) { return a.at - b.at; });
        stamps.forEach(function (stamp, index) {
            if (!['Intro', 'New Intro'].includes((stamp.type || {}).name) || index + 1 >= stamps.length) { return; }
            var end = stamps[index + 1].at;
            if (end - stamp.at >= 40 && end - stamp.at <= 210 && end <= duration - 300) {
                valid.push({ start: stamp.at, end: end, count: stamps.length, difference: Math.abs(length - duration) });
            }
        });
    });
    if (!valid.length || valid.some(function (a) { return valid.some(function (b) { return Math.abs(a.start - b.start) > 3 || Math.abs(a.end - b.end) > 3; }); })) { return null; }
    valid.sort(function (a, b) { return b.count - a.count || a.difference - b.difference; });
    return [valid[0].start, valid[0].end];
}

function episodeLabel(video) {
    var value = String(video && video.episode !== undefined && video.episode !== null ? video.episode : '').trim();
    if (!value) { return '單集'; }
    return /^[0-9.]+$/.test(value) ? '第 ' + value + ' 集' : value;
}

function watchUrl(video) {
    return './watch?id=' + encodeURIComponent(video.sn) +
        (video.resolution ? '&res=' + encodeURIComponent(video.resolution) : '');
}

/* Cover art comes out of the episode itself: /thumbnail.webp grabs a frame with
   ffmpeg and caches it. It sits over the generated gradient plate, and the
   capture-phase error handler below drops it again when the server has nothing
   to grab -- which is what leaves the plate showing. */
function thumbImg(video) {
    if (!video || !video.sn) { return ''; }
    return '<img class="agp-art-img" alt="" loading="lazy" src="./thumbnail.webp?id=' +
        AGP.escapeHtml(encodeURIComponent(video.sn)) + '">';
}

document.addEventListener('error', function (event) {
    var target = event.target;
    if (target && target.classList && target.classList.contains('agp-art-img')) {
        target.remove();
    }
}, true);

/* Bahamut ships danmaku as an .ass track. Reading the dialogue lines back out
   gives the sidebar its list without a second request. */
function parseDanmakuList(assText) {
    var rows = [];
    String(assText || '').split(/\r?\n/).forEach(function (line) {
        if (line.indexOf('Dialogue:') !== 0) { return; }
        var fields = line.slice('Dialogue:'.length).split(',');
        if (fields.length < 10) { return; }
        var start = fields[1].trim();
        var text = fields.slice(9).join(',')
            .replace(/\{[^}]*\}/g, '')
            .replace(/\\[Nnh]/g, ' ')
            .trim();
        if (!text) { return; }
        var parts = start.split(':');
        if (parts.length !== 3) { return; }
        var seconds = (parseInt(parts[0], 10) * 3600) + (parseInt(parts[1], 10) * 60) + parseFloat(parts[2]);
        if (!isFinite(seconds)) { return; }
        rows.push({ time: seconds, text: text });
    });
    rows.sort(function (a, b) { return a.time - b.time; });
    return rows;
}

/* ASS has no author IDs. Use several differently worded, time-separated votes
   near the start; a single "空降 23:45" or copied spam must never skip an OP. */
function danmakuOpening(rows, duration) {
    if (duration < 600) { return null; }
    var jump = /(?:空降|跳(?:過|过)?(?:片頭|片头|op)|(?:op|片頭|片头)\s*(?:結束|结束))\s*(?:到|至|在|:|：|->|→)?\s*(\d{1,2}):(\d{2})(?!\d)/i;
    var votes = [];
    rows.forEach(function (row) {
        if (row.time < 0 || row.time > 240) { return; }
        var match = jump.exec(row.text);
        if (!match || Number(match[2]) >= 60) { return; }
        var target = Number(match[1]) * 60 + Number(match[2]);
        if (target < 45 || target > Math.min(360, duration * 0.25) ||
            target > duration - 300 || row.time > target + 15) { return; }
        votes.push({ target: target, time: row.time, text: row.text.trim().toLowerCase() });
    });
    if (votes.length < 3) { return null; }
    votes.sort(function (a, b) { return a.target - b.target; });
    var bestStart = 0;
    var bestLength = 0;
    var right = 0;
    for (var i = 0; i < votes.length; i += 1) {
        if (right < i) { right = i; }
        while (right < votes.length && votes[right].target - votes[i].target <= 7) { right += 1; }
        if (right - i > bestLength) { bestStart = i; bestLength = right - i; }
    }
    var best = votes.slice(bestStart, bestStart + bestLength);
    if (best.length < 3 || new Set(best.map(function (v) { return v.text; })).size < 2 ||
        new Set(best.map(function (v) { return Math.floor(v.time / 8); })).size < 2) {
        return null;
    }
    return { start: 0, end: best[Math.floor(best.length / 2)].target, source: '彈幕' };
}

/* --- player -------------------------------------------------------------- */

function AgpPlayer(shell, options) {
    this.shell = shell;
    this.videoData = options.videoData;
    this.seriesInfo = options.seriesInfo || null;
    /* 每一集自己算自己的十秒窗 —— 上一集留下的時間戳會讓新的一集開頭幾秒
       記不下去 */
    resetSetTime(this.videoData && this.videoData.sn);
    this.series = options.series || [];
    this.onTimeUpdate = options.onTimeUpdate || function () { };
    this.onDanmakuLoaded = options.onDanmakuLoaded || function () { };

    this.ass = null;
    this.hudTimer = null;
    this.idleTimer = null;
    this.nextTimer = null;
    this.menuView = null;
    this.scrubbing = false;
    this.danmakuEnabled = readStore('agp-danmaku', '1') === '1';
    this.danmakuOpacity = Number(readStore('agp-danmaku-opacity', '100')) || 100;
    this.danmakuArea = readStore('agp-danmaku-area', '100');
    this.aspectMode = readStore('agp-aspect', 'contain');
    this.pseudoFullscreen = false;
    this.autoNext = readStore('agp-auto-next', '1') === '1';
    this.skipMode = readStore('agp-opening-skip', 'aniskip-first');
    if (!OPENING_SKIP_MODES.some(function (mode) { return mode.value === this.skipMode; }, this)) {
        this.skipMode = 'aniskip-first';
    }
    this.pipEnabled = readStore('agp-pip-enabled', '1') === '1';
    this.danmakuRows = [];
    this.danmakuIntro = null;
    this.aniskipIntro = null;
    this.skipDurationKey = 0;
    this.skipRequestKey = '';
    this.skipRetryAfter = 0;
    /* Native reports what the screen is actually at, so the first drag starts
       from what the viewer is looking at rather than from a number the browser
       build had to remember for itself. */
    /* The B shortcut that cycled brightness is gone: one stray key press dimmed
       the picture with no visible cause, and the dim was remembered. Anything
       it left behind is cleared once, so those viewers get their picture back;
       the 畫面亮度 setting still saves as before afterwards. */
    if (!NATIVE && readStore('agp-brightness-reset', '') !== '1') {
        writeStore('agp-brightness', '1');
        writeStore('agp-brightness-reset', '1');
    }
    this.brightness = NATIVE
        ? NATIVE.brightness
        : Math.min(1, Math.max(MIN_BRIGHTNESS, Number(readStore('agp-brightness', '1')) || 1));
    this.rate = Number(readStore('agp-rate', '1')) || 1;
    this.isTouch = window.matchMedia(TOUCH_PLAYER_QUERY).matches;

    this.build();
}

AgpPlayer.prototype.build = function () {
    var self = this;
    var shell = this.shell;

    shell.className = 'player-shell is-custom-player' + (this.isTouch ? ' is-touch-player' : '');
    shell.tabIndex = 0;
    shell.setAttribute('aria-label', '影片播放器');
    shell.innerHTML =
        '<video id="player" playsinline webkit-playsinline preload="metadata"></video>' +
        /* On touch the surface is only the gesture pad -- announcing it as a
           play/pause button hands VoiceOver a control whose activation goes
           nowhere, because the tap belongs to attachGestures(). */
        (this.isTouch
            ? '<div class="desktop-player-surface"></div>'
            : '<button class="desktop-player-surface" type="button" aria-label="播放或暫停"></button>') +
        '<div class="desktop-player-overlay">' +
        '<div class="danmaku-layer" id="danmakuLayer"></div>' +
        '<div class="player-dim" id="playerDim"></div>' +
        '<div class="desktop-player-loader" id="playerLoader">' + AGP.icon('loader', 34) + '</div>' +
        '<div class="desktop-player-caption" id="playerCaption" hidden><span></span></div>' +
        '<div class="player-hud" id="playerHud" hidden></div>' +
        '<div class="touch-player-center" id="touchCenter"' + (this.isTouch ? '' : ' hidden') + '>' +
        '<button type="button" data-action="back" aria-label="倒退 10 秒">' + AGP.icon('rotateCcw', 26) + '<b>10</b></button>' +
        '<button type="button" class="touch-player-play" data-action="toggle" aria-label="播放或暫停">' +
        AGP.icon('play', 33) + '</button>' +
        '<button type="button" data-action="forward" aria-label="快進 10 秒">' + AGP.icon('rotateCw', 26) + '<b>10</b></button>' +
        '</div>' +
        '<div class="player-next" id="playerNext" hidden></div>' +
        '<div class="player-downloading" id="playerDownloading" hidden></div>' +
        '<button class="player-skip-intro" id="skipIntro" type="button" data-action="skip-intro" hidden></button>' +
        '<div class="desktop-player-menu settings-menu" id="settingsMenu" hidden></div>' +
        '<div class="desktop-player-menu chapter-menu" id="episodeMenu" hidden></div>' +
        '<div class="desktop-player-controls" id="playerControls">' +
        '<div class="desktop-player-progress">' +
        '<input id="playerSeek" type="range" min="0" max="1000" value="0" step="1" aria-label="播放進度">' +
        '<output id="playerSeekTip" hidden></output>' +
        '</div>' +
        '<div class="desktop-player-control-row">' +
        '<div class="desktop-player-control-group">' +
        '<button class="desktop-player-icon-button" type="button" data-action="prev" aria-label="上一集">' +
        AGP.icon('skipBack', 23) + '</button>' +
        '<button class="desktop-player-icon-button" type="button" data-action="toggle" id="playToggle" aria-label="播放">' +
        AGP.icon('play', 23) + '</button>' +
        '<button class="desktop-player-icon-button" type="button" data-action="next" aria-label="下一集">' +
        AGP.icon('skipForward', 23) + '</button>' +
        '<div class="desktop-player-volume">' +
        '<button class="desktop-player-icon-button" type="button" data-action="mute" id="muteToggle"' +
        ' aria-label="靜音" aria-pressed="false">' +
        AGP.icon('volume', 23) + '</button>' +
        '<input id="playerVolume" type="range" min="0" max="100" value="100" aria-label="音量">' +
        '</div>' +
        '<div class="desktop-player-time"><b id="timeCurrent">0:00</b><i>/</i><i id="timeTotal">0:00</i></div>' +
        '<button class="desktop-player-chapter-button" type="button" id="episodeChip"' +
        ' aria-haspopup="true" aria-expanded="false">' +
        '<span id="episodeChipLabel">載入中</span>' + AGP.icon('chevronDown', 16) + '</button>' +
        '</div>' +
        '<div class="desktop-player-control-group desktop-player-control-actions">' +
        '<button class="desktop-player-icon-button" type="button" data-action="danmaku" id="danmakuToggle"' +
        ' aria-label="彈幕" aria-pressed="false">' +
        AGP.icon('danmaku', 23) + '</button>' +
        '<button class="desktop-player-icon-button" type="button" data-action="settings" id="settingsToggle"' +
        ' aria-label="設定" aria-haspopup="true" aria-expanded="false">' +
        AGP.icon('settings', 23) + '</button>' +
        '<button class="desktop-player-icon-button" type="button" data-action="pip" id="pipToggle" aria-label="子母畫面">' +
        AGP.icon('pip', 23) + '</button>' +
        '<button class="desktop-player-icon-button" type="button" data-action="fullscreen" id="fullscreenToggle"' +
        ' aria-label="全螢幕" aria-pressed="false">' +
        AGP.icon('expand', 23) + '</button>' +
        '</div></div></div></div>';

    this.video = shell.querySelector('video');
    this.surface = shell.querySelector('.desktop-player-surface');
    this.loader = shell.querySelector('#playerLoader');
    this.hud = shell.querySelector('#playerHud');
    this.seek = shell.querySelector('#playerSeek');
    this.seekTip = shell.querySelector('#playerSeekTip');
    this.volume = shell.querySelector('#playerVolume');
    this.timeCurrent = shell.querySelector('#timeCurrent');
    this.timeTotal = shell.querySelector('#timeTotal');
    this.settingsMenu = shell.querySelector('#settingsMenu');
    this.episodeMenu = shell.querySelector('#episodeMenu');
    this.danmakuLayer = shell.querySelector('#danmakuLayer');
    this.nextBox = shell.querySelector('#playerNext');
    this.dim = shell.querySelector('#playerDim');
    this.episodeChipLabel = shell.querySelector('#episodeChipLabel');
    this.downloadBadge = shell.querySelector('#playerDownloading');
    this.skipButton = shell.querySelector('#skipIntro');

    /* 邊看邊下載: 這一集還在下載, 要走 HLS 而不是完成檔. 串流讀的全是本機磁碟上
       已經下好的分片, 不會為了播放再跟動畫瘋多要一份影片 */
    this.streaming = !!this.videoData.streaming;
    this.streamMode = this.videoData.pending ? 'pending' : '';
    this.streamAttached = false;
    this.streamTotalDuration = 0;
    this.streamReadyDuration = 0;
    this.streamTargetDuration = 10;
    this.streamPlaylistId = null;
    this.streamRetries = 0;

    /* Something to look at while the first bytes arrive, instead of a black box. */
    this.video.poster = activityWatchUrl('./thumbnail.webp?id=' + encodeURIComponent(this.videoData.sn));
    /* 串流要等第一次狀態回來才知道下到哪一片, 這裡先不接來源 */
    if (!this.streaming) { this.attachSource(); }
    this.video.playbackRate = this.rate;
    this.video.volume = Math.min(1, Math.max(0, Number(readStore('agp-volume', '1'))));
    this.volume.value = String(Math.round(this.video.volume * 100));

    this.applyAspect();
    this.applyBrightness();
    this.applyDanmakuStyle();
    this.syncDanmakuButton();
    this.syncPipButton();
    this.episodeChipLabel.textContent = episodeLabel(this.videoData) + ' · ' + this.videoData.anime_name;

    this.wire();
    this.attachGestures();
    this.showControls();
    this.loadDanmaku();

    /* Desktop autoplays muted-free because the file is same-origin and the
       navigation was user-initiated; a rejected promise just leaves the poster
       frame up, which is the right fallback. */
    this.wantsAutoplay = !this.isTouch && !window.AgpActivityPlayer;
    if (this.streaming) {
        /* 串流的起播由 maybeAutoplay() 等到緩衝夠了才放行 */
        this.showDownloading(this.videoData.pending ? '正在準備下載…' : '正在解析…');
        this.startStreamStatus();
    } else {
        this.maybeAutoplay();
    }
};

/* 邊看邊下載: 播放追上下載之前, 先讓下載跑出這麼多秒的緩衝再自動起播. 太短的話
   開場沒幾秒就會卡住, 太長則是白等 —— 一集 24 分鐘的番, 45 秒大約是 3% */
var STREAM_HEAD_START = 45;
var STREAM_POLL_INTERVAL = 5000;
/* 從按下下載到任務建立進度紀錄, 願意等多久. 排隊中的任務可能卡在上一集
   後面, 所以這個寬限要比一次解析長得多 */
var STREAM_PENDING_GRACE = 120000;


AgpPlayer.prototype.attachSource = function () {
    /* 已經在片庫裡的走完成檔, 還在下載的走 HLS. 兩條路都只讀本機磁碟 */
    if (this.streaming) { this.attachStream(); return; }
    this.sourceRetryAttempted = false;
    this.video.src = activityWatchUrl('./get_video.mp4?id=' + encodeURIComponent(this.videoData.sn) +
        (this.videoData.resolution ? '&res=' + encodeURIComponent(this.videoData.resolution) : ''));
};

AgpPlayer.prototype.retryFileSource = function (manual) {
    if (this.streaming || !this.video.getAttribute('src') || (this.sourceRetryAttempted && !manual)) { return false; }
    this.sourceRetryAttempted = true;
    var at = this.video.currentTime;
    // The Activity restores the room clock on loadedmetadata itself.
    if (at > 0 && !window.AgpActivityPlayer) { this.resumeOnMetadata(at, false); }
    this.video.load();
    return true;
};

AgpPlayer.prototype.playbackError = function (error) {
    if (error && error.name === 'AbortError') { return; }
    var code = this.video.error && this.video.error.code;
    var reason = error && error.name === 'NotAllowedError' ? 'autoplay' :
        code === 2 ? 'network' : code === 3 ? 'decode' :
        (code === 4 || (error && error.name === 'NotSupportedError')) ? 'unsupported' : 'source';
    this.loader.hidden = true;
    this.updatePlayButtons();
    if (window.AgpActivityPlayer) { window.AgpActivityPlayer.playbackError(reason); }
    else {
        this.flash(reason === 'autoplay' ? '請按播放開始觀看' :
            reason === 'unsupported' || reason === 'decode' ? '無法解碼影片，或影片來源無法讀取' : '影片載入失敗，請再按播放重試');
    }
};

// Every play attempt must consume its rejection, including clicks and room sync.
AgpPlayer.prototype.play = function () {
    if (this.playPromise) { return this.playPromise; }
    var self = this;
    this.playPromise = (async function () {
        try {
            try { await self.video.play(); }
            catch (error) {
                var code = self.video.error && self.video.error.code;
                if ((error.name === 'NotSupportedError' || code === 2 || code === 4) &&
                    self.retryFileSource()) {
                    await self.video.play();
                } else { throw error; }
            }
            if (window.AgpActivityPlayer) { window.AgpActivityPlayer.playbackStarted(); }
            return true;
        } catch (error) {
            self.playbackError(error);
            return false;
        } finally {
            self.playPromise = null;
        }
    }());
    return this.playPromise;
};

AgpPlayer.prototype.attachStream = function () {
    var self = this;
    var url = activityWatchUrl('./hls/playlist.m3u8?id=' + encodeURIComponent(this.videoData.sn));
    this.destroyStream();
    this.streamAttached = true;

    /* Safari 跟 iOS 走原生: iPhone 上根本沒有 MSE, hls.js 到那邊是接不上的. 原生
       播放器自己會讀 #EXT-X-START, 所以起播點不必另外交代 */
    if (typeof window.Hls !== 'function' || !window.Hls.isSupported()) {
        if (this.video.canPlayType('application/vnd.apple.mpegurl')) {
            this.video.src = url;
        } else {
            this.streamAttached = false;
            this.flash('這個瀏覽器不支援邊看邊下載');
        }
        return;
    }

    var hls = new window.Hls({
        /* 清單沒有 #EXT-X-ENDLIST 之前 hls.js 一律當直播處理, 預設起播點會落在尾端,
           也就是把已經下載好的部分整個跳過. 0 才是從頭放 */
        startPosition: 0,
        /* 分片就躺在本機磁碟上, 這些逾時是留給「還在寫入」的那一片, 不是留給網路的 */
        manifestLoadingTimeOut: 20000,
        fragLoadingTimeOut: 20000,
        lowLatencyMode: false
    });
    hls.on(window.Hls.Events.ERROR, function (event, data) { self.onStreamError(hls, data); });
    hls.on(window.Hls.Events.MANIFEST_PARSED, function () { self.streamRetries = 0; });
    hls.loadSource(url);
    hls.attachMedia(this.video);
    this.hls = hls;
};

AgpPlayer.prototype.onStreamError = function (hls, data) {
    var self = this;
    var Hls = window.Hls;
    if (!data || !data.fatal) { return; }

    if (data.type === Hls.ErrorTypes.NETWORK_ERROR) {
        /* 播放追過下載的時候清單會回 404. 那不是壞掉, 是還沒下到 —— 退避重試就好,
           把播放器拆掉才是真的看不成 */
        this.streamRetries = (this.streamRetries || 0) + 1;
        if (this.streamRetries > 24) {
            this.flash('串流中斷，請稍後再試');
            this.destroyStream();
            return;
        }
        clearTimeout(this.streamRetryTimer);
        this.streamRetryTimer = setTimeout(function () {
            try { hls.startLoad(); } catch (error) { /* 期間被 destroy 掉了 */ }
        }, Math.min(8000, 400 * this.streamRetries));
        return;
    }
    if (data.type === Hls.ErrorTypes.MEDIA_ERROR) {
        try { hls.recoverMediaError(); } catch (error) { this.destroyStream(); }
        return;
    }
    this.flash('串流播放失敗');
    this.destroyStream();
};

AgpPlayer.prototype.destroyStream = function () {
    clearTimeout(this.streamRetryTimer);
    this.streamAttached = false;
    if (this.hls) {
        try { this.hls.destroy(); } catch (error) { /* 已經拆過了 */ }
        this.hls = null;
    }
};

AgpPlayer.prototype.rebuildStream = function () {
    /* 重試任務可能改抓了別的清晰度, 分片名字整組換掉. hls.js 接不回去, 只能重建;
       位置留著, 落地之後再跳回去 */
    var at = this.video.currentTime || 0;
    this.destroyStream();
    this.attachStream();
    this.resumeOnMetadata(at, !this.video.paused);
};

/* 整集多長從第一秒就知道了 —— m3u8 是下載任何一片之前就整份寫下來的. video.duration
   在串流時只到已經下載的地方, 每幾秒往右跳一次, 拿它當總長度的話進度條的右端會
   一路漂移, 時間顯示也會一直變 */
AgpPlayer.prototype.playableDuration = function () {
    if (this.streaming && this.streamTotalDuration > 0) { return this.streamTotalDuration; }
    return this.video.duration || 0;
};

/* 能跳到哪裡是另一回事: 只有已經落地的分片播得動 */
AgpPlayer.prototype.seekableDuration = function () {
    if (this.streaming && this.streamReadyDuration > 0) { return this.streamReadyDuration; }
    return this.video.duration || 0;
};

AgpPlayer.prototype.clampSeek = function (seconds) {
    var limit = this.seekableDuration();
    if (!limit) { return 0; }
    if (seconds <= limit) { return Math.max(0, seconds); }
    this.flash('還沒下載到這裡');
    /* 停在最後一片的前面一點, 免得剛好落在正在寫入的邊界上 */
    return Math.max(0, limit - 1);
};

AgpPlayer.prototype.maybeAutoplay = function () {
    if (!this.wantsAutoplay) { return; }
    if (this.streaming) {
        if (!this.streamAttached) { return; }
        /* 先讓下載跑出一段緩衝再開始. 直接播的話, 兩條下載執行緒的速度只要跟不上
           影片的位元率, 開場沒多久就會卡住, 然後每幾秒卡一次 */
        if (this.streamReadyDuration < STREAM_HEAD_START && this.streamMode !== 'finalising') {
            return;
        }
    }
    this.wantsAutoplay = false;
    this.play();
};

AgpPlayer.prototype.resumeOnMetadata = function (seconds, play) {
    var self = this;
    this.video.addEventListener('loadedmetadata', function handoff() {
        self.video.removeEventListener('loadedmetadata', handoff);
        if (seconds > 0) { self.video.currentTime = self.clampSeek(seconds); }
        if (play) {
            self.play();
        }
    });
};

AgpPlayer.prototype.showDownloading = function (text) {
    if (!this.downloadBadge) { return; }
    if (!text) { this.downloadBadge.hidden = true; return; }
    this.downloadBadge.hidden = false;
    this.downloadBadge.textContent = text;
};

AgpPlayer.prototype.downloadingLabel = function (data) {
    if (data.mode === 'finalising') { return '下載完成，正在合併…'; }
    if (data.mode === 'parsing') { return this.streamMode === 'pending' ? '正在準備下載…' : '正在解析…'; }
    var rate = Math.round(Number(data.rate) || 0);
    var suffix = data.resolution ? ' · ' + data.resolution + 'P' : '';
    return '邊看邊下載 ' + rate + '%' + suffix;
};

AgpPlayer.prototype.startStreamStatus = function () {
    var self = this;
    if (!this.streaming || this.streamTimer) { return; }
    this.pollStreamStatus();
    this.streamTimer = setInterval(function () { self.pollStreamStatus(); }, STREAM_POLL_INTERVAL);
};

AgpPlayer.prototype.stopStreamStatus = function () {
    clearInterval(this.streamTimer);
    this.streamTimer = null;
};

AgpPlayer.prototype.pollStreamStatus = async function () {
    if (!this.streaming) { return; }
    var data;
    try {
        var response = await fetch(activityWatchUrl('./hls/status.json?id=' + encodeURIComponent(this.videoData.sn)));
        data = await response.json();
    } catch (error) {
        return;  /* 一次沒問到不算事, 五秒後再問 */
    }
    if (!this.streaming || !data) { return; }

    if (data.mode === 'none' && this.streamMode === 'pending') {
        /* 剛按下下載的那幾秒, 進度紀錄還沒建立, 伺服器只能說「沒這回事」.
           那是預期中的空窗, 不是失敗 —— 但也不能無限等下去, 任務真的沒起來
           的話得講出來, 否則畫面會卡在「正在準備下載」一輩子 */
        this.streamPendingPolls = (this.streamPendingPolls || 0) + 1;
        if (this.streamPendingPolls * STREAM_POLL_INTERVAL < STREAM_PENDING_GRACE) {
            this.showDownloading('正在準備下載…');
            return;
        }
    }

    this.streamMode = data.mode;
    this.streamTotalDuration = Number(data.totalDuration) || 0;
    this.streamReadyDuration = Number(data.readyDuration) || 0;
    this.streamTargetDuration = Number(data.targetDuration) || 10;

    if (data.mode === 'file') { this.finishStream(data); return; }
    if (data.mode === 'none') {
        /* 任務被取消, 或者下載失敗了. 已經在播的就讓它把緩衝放完, 別把畫面收掉 */
        this.stopStreamStatus();
        this.showDownloading('下載已停止');
        return;
    }

    if (data.playlistId) {
        if (this.streamPlaylistId && data.playlistId !== this.streamPlaylistId) {
            this.streamPlaylistId = data.playlistId;
            this.rebuildStream();
        } else {
            this.streamPlaylistId = data.playlistId;
        }
    }

    this.showDownloading(this.downloadingLabel(data));
    if (!this.streamAttached && data.ready > 0) { this.attachStream(); }
    this.maybeAutoplay();
    this.updateProgress();
};

AgpPlayer.prototype.noteStreamStall = function () {
    /* 播放追上下載了. 這不是 bug, 是算術 —— 兩條下載執行緒得跟得上影片的位元率.
       講實話比默默轉圈好; 想根治只有調高 multi_downloading_segment, 而那正是這個
       功能刻意不去碰的併發數 */
    if (this.streamReadyDuration - this.video.currentTime > this.streamTargetDuration) { return; }
    var now = Date.now();
    if (now - (this.streamStallAt || 0) < 20000) { return; }
    this.streamStallAt = now;
    this.flash('下載速度跟不上播放，正在等待');
};

AgpPlayer.prototype.finishStream = function (data) {
    /* 合併完成而且進片庫了. 位置留著, 換成完成檔之後跳回同一秒 —— 觀眾不該察覺
       中間換過來源 */
    var resumeAt = this.video.currentTime || 0;
    var wasPlaying = !this.video.paused;
    this.stopStreamStatus();
    this.destroyStream();
    this.streaming = false;
    this.streamMode = 'file';
    this.videoData.streaming = false;
    this.videoData.pending = false;
    if (data.resolution) { this.videoData.resolution = data.resolution; }
    this.videoData.danmu = !!data.danmu;
    this.showDownloading(null);

    this.attachSource();
    this.resumeOnMetadata(resumeAt, wasPlaying);
    /* 彈幕的 .ass 要等合併完才生得出來, 開頁時給的是 false, 現在才讀得到 */
    this.loadDanmaku();
    this.flash('下載完成，已切換到完整影片');
};

AgpPlayer.prototype.wire = function () {
    var self = this;
    var video = this.video;
    var shell = this.shell;

    if (!this.isTouch) {
        /* On touch the surface is the gesture pad, so tapping it reveals the
           controls instead of toggling playback (that is what the big centre
           button is for). attachGestures() owns those taps. */
        this.surface.addEventListener('click', function () { self.toggle(); });
        this.surface.addEventListener('dblclick', function () { self.toggleFullscreen(); });
    }

    shell.addEventListener('click', function (event) {
        var button = event.target.closest('[data-action]');
        if (!button || button === self.surface) { return; }
        self.handleAction(button.dataset.action);
    });

    shell.querySelector('#episodeChip').addEventListener('click', function () {
        self.openEpisodeMenu();
    });

    /* Bound to the containers, which outlive the markup each open replaces. */
    this.wireMenuKeys(this.settingsMenu);
    this.wireMenuKeys(this.episodeMenu);

    if (!this.isTouch) {
        /* Revealing the chrome on pointer movement is a hover affordance. On
           touch every tap starts with a pointerdown, so wiring it there made
           the tap handler below see freshly-revealed controls and hide them
           again -- the bar could only be summoned by tapping twice. */
        ['pointermove', 'pointerdown'].forEach(function (name) {
            shell.addEventListener(name, function () { self.showControls(); });
        });
        shell.addEventListener('pointerleave', function () {
            if (!video.paused && !self.menuView) { self.hideControls(); }
        });
    }

    video.addEventListener('loadedmetadata', function () {
        self.timeTotal.textContent = AGP.formatClock(self.playableDuration());
        self.updateProgress();
    });
    video.addEventListener('timeupdate', function () {
        self.updateProgress();
        self.onTimeUpdate(video.currentTime, self.playableDuration());
        if (!video.paused) {
            setTime(self.videoData.sn, video.currentTime, false, self.playableDuration(), false);
        }
    });
    video.addEventListener('progress', function () { self.updateProgress(); });
    video.addEventListener('play', function () {
        self.updatePlayButtons();
        self.armIdleTimer();
        /* Starting the picture again is a decision not to take the next
           episode, whichever control said so. */
        self.cancelNextEpisode();
    });
    video.addEventListener('pause', function () {
        self.updatePlayButtons();
        self.showControls();
        setTime(self.videoData.sn, video.currentTime, false, self.playableDuration(), true);
    });
    video.addEventListener('waiting', function () {
        self.loader.hidden = false;
        if (self.streaming) { self.noteStreamStall(); }
    });
    video.addEventListener('playing', function () { self.loader.hidden = true; });
    video.addEventListener('canplay', function () { self.loader.hidden = true; });
    video.addEventListener('volumechange', function () {
        self.volume.value = String(Math.round(video.volume * 100));
        self.syncMuteButton();
        writeStore('agp-volume', video.volume);
    });
    video.addEventListener('ratechange', function () { self.rate = video.playbackRate; });
    video.addEventListener('ended', function () {
        setTime(self.videoData.sn, 0, true, self.playableDuration(), true);
        self.showControls();
        self.offerNextEpisode();
    });
    video.addEventListener('error', function () {
        /* 串流時錯誤歸 hls.js 管, 它自己在退避重試. 在這裡再喊一次只會蓋掉正在跑的
           復原, 還讓人以為壞了 */
        if (self.streaming) { return; }
        // An in-flight play() handles its own error and one source reload.
        if (self.playPromise) { return; }
        if ((video.error.code === 2 || video.error.code === 4) && self.retryFileSource()) { return; }
        self.playbackError(video.error);
    });

    this.seek.addEventListener('input', function () {
        self.scrubbing = true;
        var target = (Number(self.seek.value) / 1000) * self.playableDuration();
        self.timeCurrent.textContent = AGP.formatClock(target);
        self.seek.setAttribute('aria-valuetext', AGP.formatClock(target));
        self.paintSeek();
        self.showSeekTip(target);
        /* A drag is not idleness: without this the bar fades out from under
           the finger that is holding the slider. */
        self.showControls();
    });
    this.seek.addEventListener('change', function () {
        self.scrubbing = false;
        var total = self.playableDuration();
        if (total) {
            video.currentTime = self.clampSeek((Number(self.seek.value) / 1000) * total);
        }
        self.seekTip.hidden = true;
    });
    this.seek.addEventListener('pointerleave', function () {
        if (!self.scrubbing) { self.seekTip.hidden = true; }
    });

    this.volume.addEventListener('input', function () {
        video.muted = false;
        self.setVolumeSafe(Number(self.volume.value) / 100);
    });

    /* The hardware buttons, Control Centre and auto-brightness move the same
       levels the player does; the app says so when they do. */
    if (NATIVE) {
        window.addEventListener('agpnativechange', function () {
            self.brightness = NATIVE.brightness;
            self.volume.value = String(Math.round(NATIVE.volume * 100));
        });
    }

    document.addEventListener('fullscreenchange', function () { self.syncFullscreenButton(); });
    document.addEventListener('webkitfullscreenchange', function () { self.syncFullscreenButton(); });

    document.addEventListener('keydown', function (event) { self.handleKey(event); });

    document.addEventListener('click', function (event) {
        if (!self.menuView) { return; }
        /* Opening a sub-view replaces the menu's markup while this click is
           still bubbling, so event.target is already detached by the time we
           run and shell.contains() says "outside". composedPath() still
           remembers where the click really happened. */
        var path = event.composedPath ? event.composedPath() : [];
        if (path.indexOf(shell) !== -1 || shell.contains(event.target)) { return; }
        self.closeMenus();
    });

    window.addEventListener('beforeunload', function () {
        if (video.currentTime > 0 && !video.ended) {
            setTime(self.videoData.sn, video.currentTime, false, video.duration, true);
        }
    });

    /* beforeunload does not fire when the page goes into the back/forward cache
       (iOS Safari, and any in-app browser that swipes back), and it never fires
       for a tab that is merely backgrounded. Both of those are how people
       actually leave a video, so the last position is written here too. */
    window.addEventListener('pagehide', function () { flushTimeOnLeave(self); });
    document.addEventListener('visibilitychange', function () {
        if (document.visibilityState === 'hidden') { flushTimeOnLeave(self); }
    });
};

AgpPlayer.prototype.handleAction = function (action) {
    switch (action) {
        case 'toggle': this.toggle(); break;
        case 'back': this.nudge(-SKIP_SECONDS); break;
        case 'forward': this.nudge(SKIP_SECONDS); break;
        case 'mute': this.toggleMute(); break;
        case 'danmaku': this.setDanmaku(!this.danmakuEnabled); break;
        case 'settings': this.toggleSettings(); break;
        case 'pip': this.togglePip(); break;
        case 'skip-intro': this.skipOpening(); break;
        case 'fullscreen': this.toggleFullscreen(); break;
        case 'prev': this.goRelative(-1); break;
        case 'next': this.goRelative(1); break;
        default: break;
    }
};

AgpPlayer.prototype.toggle = function () {
    var self = this;
    if (this.video.paused) {
        if (this.video.error) { this.retryFileSource(true); }
        this.play().then(function (started) { if (started) { self.flash('播放'); } });
    } else {
        this.video.pause();
        this.flash('暫停');
    }
};

AgpPlayer.prototype.nudge = function (delta) {
    if (!this.video.duration) { return; }
    this.video.currentTime = this.clampSeek(this.video.currentTime + delta);
    this.flash((delta > 0 ? '快進 ' : '倒退 ') + Math.abs(delta) + ' 秒');
    this.showControls();
};

AgpPlayer.prototype.toggleMute = function () {
    this.video.muted = !this.video.muted;
    this.flash(this.video.muted ? '靜音' : '取消靜音');
};

AgpPlayer.prototype.syncMuteButton = function () {
    var button = this.shell.querySelector('#muteToggle');
    var muted = this.video.muted;
    /* The icon shows whether anything is audible; the label and pressed state
       have to describe the toggle itself, which only flips video.muted. */
    var silent = muted || this.video.volume === 0;
    button.innerHTML = AGP.icon(silent ? 'volumeOff' : 'volume', 23);
    button.classList.toggle('active', silent);
    button.setAttribute('aria-pressed', muted ? 'true' : 'false');
    button.setAttribute('aria-label', muted ? '取消靜音' : '靜音');
};

AgpPlayer.prototype.updatePlayButtons = function () {
    var paused = this.video.paused;
    var main = this.shell.querySelector('#playToggle');
    main.innerHTML = AGP.icon(paused ? 'play' : 'pause', 23);
    main.setAttribute('aria-label', paused ? '播放' : '暫停');
    var touch = this.shell.querySelector('.touch-player-play');
    if (touch) { touch.innerHTML = AGP.icon(paused ? 'play' : 'pause', 33); }
};

AgpPlayer.prototype.paintSeek = function () {
    var video = this.video;
    var total = this.playableDuration();
    var played = total ? (video.currentTime / total) * 100 : 0;
    if (this.scrubbing) { played = Number(this.seek.value) / 10; }
    var buffered = 0;
    if (video.buffered && video.buffered.length && total) {
        buffered = (video.buffered.end(video.buffered.length - 1) / total) * 100;
    }
    buffered = Math.max(buffered, played);
    /* 邊看邊下載時多一段: 已經落地但還沒解碼進緩衝的部分. 沒有它的話進度條看起來
       就像整集只有緩衝那一截存在, 觀眾不知道自己其實可以往前拖到哪 */
    var downloaded = this.streaming && total
        ? Math.max(buffered, (this.streamReadyDuration / total) * 100)
        : 100;
    this.seek.style.background =
        'linear-gradient(to right, #ff0033 0%, #ff0033 ' + played + '%, ' +
        'rgb(255 255 255 / 72%) ' + played + '%, rgb(255 255 255 / 72%) ' + buffered + '%, ' +
        'rgb(255 255 255 / 32%) ' + buffered + '%, rgb(255 255 255 / 32%) ' + downloaded + '%, ' +
        'rgb(255 255 255 / 14%) ' + downloaded + '%, rgb(255 255 255 / 14%) 100%)';
};

AgpPlayer.prototype.updateProgress = function () {
    var video = this.video;
    var total = this.playableDuration();
    if (!this.scrubbing) {
        this.seek.value = String(total ? Math.round((video.currentTime / total) * 1000) : 0);
        this.timeCurrent.textContent = AGP.formatClock(video.currentTime);
        this.seek.setAttribute('aria-valuetext', AGP.formatClock(video.currentTime) +
            (total ? ' / ' + AGP.formatClock(total) : ''));
    }
    if (total) { this.timeTotal.textContent = AGP.formatClock(total); }
    this.paintSeek();
    this.loadOpeningSkip();
    this.syncSkipButton();
};

AgpPlayer.prototype.showSeekTip = function (seconds) {
    var ratio = Number(this.seek.value) / 1000;
    this.seekTip.hidden = false;
    this.seekTip.textContent = AGP.formatClock(seconds);
    /* The bubble is centred on the thumb, so at either end of the bar half of
       it would sit outside the row and be clipped away. Keep that half in. */
    var lane = this.seekTip.parentNode.getBoundingClientRect().width;
    var margin = lane ? (this.seekTip.getBoundingClientRect().width / 2) / lane : 0;
    this.seekTip.style.left =
        (Math.max(margin, Math.min(1 - margin, ratio)) * 100) + '%';
};

AgpPlayer.prototype.flash = function (message) {
    var self = this;
    this.hud.hidden = false;
    this.hud.classList.remove('is-bar');
    this.hud.textContent = message;
    /* Restarting the animation needs a reflow between the removal and the
       re-add, otherwise a repeated tap shows nothing at all. */
    this.hud.style.animation = 'none';
    void this.hud.offsetWidth;
    this.hud.style.animation = '';
    clearTimeout(this.hudTimer);
    this.hudTimer = setTimeout(function () { self.hud.hidden = true; }, 900);
};

AgpPlayer.prototype.showControls = function () {
    this.shell.classList.add('controls-visible');
    /* The tap handler refuses to hide a bar this fresh, so the first tap of a
       double tap can never take it away. */
    this.controlsShownAt = Date.now();
    this.armIdleTimer();
};

AgpPlayer.prototype.hideControls = function () {
    if (this.menuView) { return; }
    this.shell.classList.remove('controls-visible');
    this.seekTip.hidden = true;
};

AgpPlayer.prototype.armIdleTimer = function () {
    var self = this;
    clearTimeout(this.idleTimer);
    if (this.video.paused || this.menuView) { return; }
    this.idleTimer = setTimeout(function () { self.hideControls(); },
        this.isTouch ? TOUCH_CONTROLS_IDLE_MS : CONTROLS_IDLE_MS);
};

/* --- brightness and volume ------------------------------------------------ */

/* No browser exposes screen brightness to a page, so in a browser "brightness"
   dims the picture with an overlay — what every mobile web player does, and why
   it is labelled 畫面亮度 rather than 螢幕亮度 there. In the iOS app the bridge
   hands over the real thing, and the label changes to match. */
AgpPlayer.prototype.applyBrightness = function () {
    if (NATIVE) {
        /* Dimming the picture too would apply the same drop twice. */
        if (this.dim) { this.dim.style.opacity = '0'; }
        NATIVE.setBrightness(this.brightness);
        return;
    }
    if (!this.dim) { return; }
    this.dim.style.opacity = String(1 - this.brightness);
    writeStore('agp-brightness', this.brightness);
};

/* The floor stops a web viewer blacking the picture out with no way back. iOS
   never turns the backlight fully off, so the app has no such trap and gets the
   whole range. */
AgpPlayer.prototype.setBrightness = function (value) {
    this.brightness = Math.min(1, Math.max(NATIVE ? 0 : MIN_BRIGHTNESS, value));
    this.applyBrightness();
    return this.brightness;
};

/* iOS ignores writes to HTMLMediaElement.volume — the hardware buttons own it.
   Probing once tells the gesture handler whether it has to route audio through
   a gain node to have any effect at all. */
AgpPlayer.prototype.volumeIsLocked = function () {
    if (this.volumeLocked !== undefined) { return this.volumeLocked; }
    var original = this.video.volume;
    var probe = original > 0.5 ? 0.3 : 0.7;
    this.video.volume = probe;
    this.volumeLocked = Math.abs(this.video.volume - probe) > 0.01;
    if (!this.volumeLocked) { this.video.volume = original; }
    return this.volumeLocked;
};

/* WebAudio can still attenuate a locked element, at the cost of taking the
   audio off the native path (AirPlay and the iOS route picker follow the
   element, not the graph). Built lazily so a viewer who never uses the volume
   gesture keeps the plain path. */
AgpPlayer.prototype.ensureGain = function () {
    if (this.gain !== undefined) { return this.gain; }
    var Context = window.AudioContext || window.webkitAudioContext;
    if (!Context) { this.gain = null; return null; }
    try {
        var context = new Context();
        var source = context.createMediaElementSource(this.video);
        var gain = context.createGain();
        source.connect(gain);
        gain.connect(context.destination);
        this.audioContext = context;
        this.gain = gain;
    } catch (error) {
        console.warn('無法建立音訊增益節點：', error);
        this.gain = null;
    }
    return this.gain;
};

AgpPlayer.prototype.effectiveVolume = function () {
    if (NATIVE) { return NATIVE.volume; }
    if (this.gain) { return this.gain.gain.value; }
    return this.video.muted ? 0 : this.video.volume;
};

/* Returns the level actually applied, or null when the platform refuses. */
AgpPlayer.prototype.setVolumeSafe = function (value) {
    var level = Math.min(1, Math.max(0, value));
    if (NATIVE) {
        /* The system output level, not the element's: this is the same slider
           the hardware buttons move, so nothing has to be routed off the
           native audio path to make it work. */
        NATIVE.setVolume(level);
        this.volume.value = String(Math.round(level * 100));
        return level;
    }
    if (!this.volumeIsLocked()) {
        this.video.muted = false;
        this.video.volume = level;
        return level;
    }
    var gain = this.ensureGain();
    if (!gain) { return null; }
    if (this.audioContext && this.audioContext.state === 'suspended') {
        this.audioContext.resume();
    }
    gain.gain.value = level;
    writeStore('agp-volume', level);
    this.volume.value = String(Math.round(level * 100));
    return level;
};

/* --- touch gestures -------------------------------------------------------- */

/* Drag up/down on the right half for volume, on the left half for brightness,
   sideways anywhere to scrub — the layout every mobile video app uses. */
AgpPlayer.prototype.attachGestures = function () {
    if (!this.isTouch) { return; }

    var self = this;
    /* The gesture pad has to be the shell, not the surface: the overlay above
       the surface carries the big centre buttons, and a drag that starts on
       one of them never reached a listener bound to the surface alone. The
       geometry still comes from the surface -- the picture is what the zones
       are about. */
    var pad = this.shell;
    var gesture = null;
    var lastTap = { time: 0, zone: '' };

    this.surface.style.touchAction = 'none';
    var center = this.shell.querySelector('#touchCenter');
    if (center) { center.style.touchAction = 'none'; }

    function zoneOf(clientX, rect) {
        return (clientX - rect.left) / rect.width < 0.5 ? 'left' : 'right';
    }

    /* A menu or the next-episode card owns its whole area. The control bar
       does not: on a phone it covers the bottom 40% of the picture, so only
       its actual widgets are off-limits and a drag started in the gaps
       between them still scrubs. */
    function isChrome(target) {
        if (!target || !target.closest) { return false; }
        if (target.closest('.desktop-player-menu, #playerNext')) { return true; }
        return !!(target.closest('#playerControls') &&
            target.closest('button, input, select, a, label'));
    }

    pad.addEventListener('pointerdown', function (event) {
        /* Nothing fades out from under a finger that is still on the glass --
           including a finger on the bar's own widgets, which leave through the
           early return below. */
        clearTimeout(self.idleTimer);
        if (event.pointerType === 'mouse' && event.button !== 0) { return; }
        /* A second finger must not take the slot the first one settles from:
           finger 1's pointerup would then be dropped, stranding its HUD and
           throwing away the seek it had lined up. */
        if (gesture) { return; }
        if (isChrome(event.target)) { return; }
        var rect = self.surface.getBoundingClientRect();
        gesture = {
            id: event.pointerId,
            rect: rect,
            x: event.clientX,
            y: event.clientY,
            zone: zoneOf(event.clientX, rect),
            axis: null,
            button: event.target.closest ? event.target.closest('[data-action]') : null,
            /* Tapping the bar's own background should not hide the bar out
               from under the finger that is reaching for a button. */
            passive: !!(event.target.closest && event.target.closest('#playerControls')),
            startTime: self.video.currentTime,
            startVolume: self.effectiveVolume(),
            startBrightness: self.brightness,
            seekTarget: null
        };
    });

    pad.addEventListener('pointermove', function (event) {
        if (!gesture || event.pointerId !== gesture.id) { return; }
        var dx = event.clientX - gesture.x;
        var dy = event.clientY - gesture.y;

        if (!gesture.axis) {
            if (Math.abs(dx) < GESTURE_LOCK_PX && Math.abs(dy) < GESTURE_LOCK_PX) { return; }
            gesture.axis = Math.abs(dx) > Math.abs(dy)
                ? 'seek'
                : (gesture.zone === 'right' ? 'volume' : 'brightness');
            /* Capture only once this is definitely a drag: capturing on
               pointerdown would swallow the click on the centre buttons. */
            if (pad.setPointerCapture) { pad.setPointerCapture(event.pointerId); }
            self.showControls();
        }

        event.preventDefault();

        if (gesture.axis === 'seek') {
            if (!self.video.duration) { return; }
            var span = self.playableDuration();
            var delta = (dx / gesture.rect.width) * GESTURE_SEEK_SPAN;
            var target = Math.min(span, Math.max(0, gesture.startTime + delta));
            gesture.seekTarget = target;
            self.flashBar('rotateCw',
                AGP.formatClock(target) + ' / ' + AGP.formatClock(span) +
                ' (' + (delta >= 0 ? '+' : '-') + Math.round(Math.abs(delta)) + 's)',
                target / span, true);
            return;
        }

        /* 70% of the player height is a full sweep — a whole screen height
           makes fine adjustment impossible on a phone. */
        var ratio = -dy / (gesture.rect.height * 0.7);

        if (gesture.axis === 'volume') {
            var applied = self.setVolumeSafe(gesture.startVolume + ratio);
            if (applied === null) {
                self.flashBar('volume', '此裝置需用實體音量鍵調整', 0, true);
                return;
            }
            self.flashBar(applied > 0 ? 'volume' : 'volumeOff',
                '音量 ' + Math.round(applied * 100) + '%', applied, true);
        } else {
            var level = self.setBrightness(gesture.startBrightness + ratio);
            self.flashBar('star', BRIGHTNESS_LABEL + ' ' + Math.round(level * 100) + '%',
                NATIVE ? level : (level - MIN_BRIGHTNESS) / (1 - MIN_BRIGHTNESS), true);
        }
    });

    function finish(event) {
        if (!gesture || event.pointerId !== gesture.id) { return; }
        var settled = gesture;
        gesture = null;
        if (pad.hasPointerCapture && pad.hasPointerCapture(event.pointerId)) {
            pad.releasePointerCapture(event.pointerId);
        }

        if (settled.axis === 'seek' && settled.seekTarget !== null) {
            self.video.currentTime = settled.seekTarget;
        }
        if (settled.axis) {
            self.hideBar();
            self.armIdleTimer();
            return;
        }

        /* A tap that landed on a button is that button's to handle. */
        if (settled.button || settled.passive) { self.armIdleTimer(); return; }

        var now = Date.now();
        if (now - lastTap.time < DOUBLE_TAP_MS && lastTap.zone === settled.zone) {
            /* Keep the stamp: zeroing it made the next tap look like a fresh
               single tap, so a run of taps skipped and hid the bar by turns. */
            lastTap = { time: now, zone: settled.zone };
            self.nudge(settled.zone === 'right' ? SKIP_SECONDS : -SKIP_SECONDS);
            return;
        }
        lastTap = { time: now, zone: settled.zone };

        /* A lone tap toggles the chrome; the centre button plays and pauses.
           The bar only goes away once it has been up for longer than a double
           tap, so a tap can always be trusted to summon it. */
        if (self.menuView) {
            self.closeMenus();
        } else if (self.shell.classList.contains('controls-visible') &&
            now - self.controlsShownAt > DOUBLE_TAP_MS) {
            self.hideControls();
        } else {
            self.showControls();
        }
    }

    /* A cancelled pointer is the browser taking the gesture over -- a page pan,
       an edge swipe, a second finger. Running the tap branch on it is what made
       the chrome blink away mid-scroll on an iPad, so a cancel only drops the
       gesture and leaves the bar where it was. */
    function abort(event) {
        if (!gesture || event.pointerId !== gesture.id) { return; }
        gesture = null;
        if (pad.hasPointerCapture && pad.hasPointerCapture(event.pointerId)) {
            pad.releasePointerCapture(event.pointerId);
        }
        self.hideBar();
        self.armIdleTimer();
    }

    pad.addEventListener('pointerup', finish);
    pad.addEventListener('pointercancel', abort);

    /* The bar's own widgets never reach finish(), so lifting a finger off one
       has to restart the idle countdown itself. */
    var controls = this.shell.querySelector('#playerControls');
    if (controls) {
        ['pointerup', 'pointercancel'].forEach(function (name) {
            controls.addEventListener(name, function () { self.showControls(); });
        });
    }
};

/* The plain HUD is a fading toast; a gesture needs one that stays for as long
   as the finger does and carries a level bar. */
AgpPlayer.prototype.flashBar = function (iconName, label, ratio, sticky) {
    clearTimeout(this.hudTimer);
    this.hud.hidden = false;
    this.hud.classList.add('is-bar');
    this.hud.style.animation = 'none';
    this.hud.innerHTML = AGP.icon(iconName, 20) +
        '<span>' + AGP.escapeHtml(label) + '</span>' +
        '<i class="player-hud-bar"><b style="width:' +
        Math.round(Math.min(1, Math.max(0, ratio)) * 100) + '%"></b></i>';
    if (!sticky) { this.hideBar(); }
};

AgpPlayer.prototype.hideBar = function () {
    var self = this;
    clearTimeout(this.hudTimer);
    this.hudTimer = setTimeout(function () {
        self.hud.hidden = true;
        self.hud.classList.remove('is-bar');
        self.hud.style.animation = '';
    }, 620);
};

/* --- danmaku ------------------------------------------------------------- */

AgpPlayer.prototype.loadDanmaku = async function () {
    if (!this.videoData.danmu) {
        this.danmakuRows = [];
        this.danmakuIntro = null;
        this.syncSkipButton();
        this.onDanmakuLoaded([]);
        return;
    }
    var url = activityWatchUrl('./get_danmu.ass?id=' + encodeURIComponent(this.videoData.sn) + '&t=' + Date.now());
    for (var attempt = 0; attempt < 3; attempt++) {
        try {
            var response = await fetch(url);
            if (!response.ok) { throw new Error('HTTP ' + response.status); }
            var text = await response.text();
            this.danmakuText = text;
            this.mountAss(text);
            this.danmakuRows = parseDanmakuList(text);
            this.danmakuIntro = danmakuOpening(this.danmakuRows, this.playableDuration());
            this.syncSkipButton();
            this.onDanmakuLoaded(this.danmakuRows);
            return;
        } catch (error) {
            if (attempt === 2) {
                console.warn('彈幕載入失敗：', error);
                this.danmakuRows = [];
                this.danmakuIntro = null;
                this.syncSkipButton();
                this.onDanmakuLoaded([]);
            }
        }
    }
};

AgpPlayer.prototype.loadOpeningSkip = function () {
    var duration = this.playableDuration();
    if (!isFinite(duration) || duration < 600) { return; }
    var rounded = Math.round(duration);
    if (rounded !== this.skipDurationKey) {
        this.skipDurationKey = rounded;
        this.danmakuIntro = danmakuOpening(this.danmakuRows, duration);
    }
    if (this.skipMode === 'off' || this.skipMode === 'danmaku-only') { return; }
    var info = this.seriesInfo;
    var title = (info && info.title) || this.videoData.anime_name || '';
    var seasonStart = (info && info.seasonStart) || '';
    var here = officialEpisode(info, this.videoData.sn);
    var episode = (here && here.episode) || this.videoData.episode || '';
    if (!title || !openingEpisode(episode)) { return; }
    var animeSkipFallback = this.skipMode !== 'aniskip-only';
    var key = this.videoData.sn + ':' + rounded + ':' + title + ':' + seasonStart + ':' + episode + ':' + animeSkipFallback;
    if (key === this.skipRequestKey) { return; }
    if (Date.now() < this.skipRetryAfter) { return; }
    this.skipRequestKey = key;
    this.aniskipIntro = null;
    this.syncSkipButton();
    var self = this;
    var lookup = window.AgpActivityPlayer
        ? serverOpeningSkip(this.videoData.sn, duration, animeSkipFallback)
        : clientOpeningSkip(title, seasonStart, episode, duration, animeSkipFallback);
    lookup
        .then(function (interval) {
            if (self.skipRequestKey !== key || !interval) { return; }
            self.aniskipIntro = interval;
            self.syncSkipButton();
        }).catch(function () {
            if (self.skipRequestKey === key) {
                self.skipRequestKey = '';
                self.skipRetryAfter = Date.now() + 30000;
            }
        });
};

AgpPlayer.prototype.selectedOpening = function () {
    switch (this.skipMode) {
        case 'off': return null;
        case 'danmaku-only': return this.danmakuIntro;
        case 'aniskip-only': return this.aniskipIntro && this.aniskipIntro.source === 'AniSkip' ? this.aniskipIntro : null;
        case 'danmaku-first': return this.danmakuIntro || this.aniskipIntro;
        default: return this.aniskipIntro || this.danmakuIntro;
    }
};

AgpPlayer.prototype.syncSkipButton = function () {
    if (!this.skipButton) { return; }
    var intro = this.selectedOpening();
    var at = this.video ? this.video.currentTime : 0;
    var ready = intro && (!this.streaming || intro.end <= this.seekableDuration());
    this.skipButton.hidden = !ready || at < Math.max(0, intro.start - 3) || at >= intro.end - 5;
    if (ready) {
        this.skipButton.textContent = '跳過片頭';
        this.skipButton.setAttribute('aria-label', '跳過片頭 · ' + intro.source);
    }
};

AgpPlayer.prototype.skipOpening = function () {
    var intro = this.selectedOpening();
    if (!intro || this.skipButton.hidden) { return; }
    this.video.currentTime = this.clampSeek(intro.end);
    this.syncSkipButton();
};

AgpPlayer.prototype.mountAss = function (text) {
    if (typeof window.ASS !== 'function') { return; }
    try {
        this.ass = new window.ASS(text, this.video, {
            container: this.danmakuLayer,
            resampling: 'video_width'
        });
    } catch (error) {
        console.warn('彈幕渲染失敗：', error);
        this.ass = null;
    }
    this.applyDanmakuStyle();
};

AgpPlayer.prototype.setDanmaku = function (enabled) {
    this.danmakuEnabled = !!enabled;
    writeStore('agp-danmaku', this.danmakuEnabled ? '1' : '0');
    this.applyDanmakuStyle();
    this.syncDanmakuButton();
    this.flash(this.danmakuEnabled ? '彈幕開啟' : '彈幕關閉');
};

AgpPlayer.prototype.syncDanmakuButton = function () {
    var button = this.shell.querySelector('#danmakuToggle');
    if (!button) { return; }
    button.classList.toggle('active', this.danmakuEnabled);
    button.setAttribute('aria-pressed', this.danmakuEnabled ? 'true' : 'false');
};

AgpPlayer.prototype.applyDanmakuStyle = function () {
    this.danmakuLayer.hidden = !this.danmakuEnabled;
    /* Pointer activity and control visibility never override this preference. */
    this.danmakuLayer.style.setProperty('--danmaku-opacity',
        String(this.danmakuOpacity / 100));
    this.shell.dataset.danmakuArea = this.danmakuArea;
    writeStore('agp-danmaku-opacity', this.danmakuOpacity);
    writeStore('agp-danmaku-area', this.danmakuArea);
};

AgpPlayer.prototype.applyAspect = function () {
    this.shell.classList.remove('aspect-cover', 'aspect-fill');
    if (this.aspectMode !== 'contain') { this.shell.classList.add('aspect-' + this.aspectMode); }
    writeStore('agp-aspect', this.aspectMode);
};

/* --- fullscreen / pip ----------------------------------------------------- */

AgpPlayer.prototype.toggleFullscreen = function () {
    var self = this;
    var element = this.shell;
    if (this.pseudoFullscreen) {
        this.setPseudoFullscreen(false);
        return;
    }
    if (document.fullscreenElement || document.webkitFullscreenElement) {
        (document.exitFullscreen || document.webkitExitFullscreen).call(document);
        return;
    }
    var request = element.requestFullscreen || element.webkitRequestFullscreen;
    if (request) {
        var result = request.call(element);
        if (result && result.catch) {
            /* Refused rather than unsupported — Safari does this inside an
               iframe, and the stand-in below is still better than nothing. */
            result.catch(function () { self.setPseudoFullscreen(true); });
        }
        return;
    }
    /* iPhone Safari exposes no element fullscreen at all: the only thing it
       offers is video.webkitEnterFullscreen(), which replaces this player with
       Apple's own and throws away the danmaku layer, the episode picker, the
       settings menu and every gesture with it. Filling the viewport ourselves
       keeps all of them, and looks the same to the reader. */
    this.setPseudoFullscreen(true);
};

/* The stand-in fullscreen: the shell pinned over the page rather than handed to
   the platform. Everything downstream keys off .is-fullscreen, so that class
   goes on too and the safe-area padding, the touch layout and the button icon
   all behave exactly as they do in the real thing. */
AgpPlayer.prototype.setPseudoFullscreen = function (on) {
    this.pseudoFullscreen = !!on;
    document.body.classList.toggle('player-pseudo-fullscreen', this.pseudoFullscreen);
    this.shell.classList.toggle('is-pseudo-fullscreen', this.pseudoFullscreen);
    /* A 16:9 episode belongs in landscape and asking costs nothing: iOS refuses
       outright, and every refusal is one the reader can undo by rotating. */
    try {
        if (this.pseudoFullscreen) {
            var lock = window.screen.orientation.lock('landscape');
            if (lock && lock.catch) { lock.catch(function () {}); }
        } else {
            window.screen.orientation.unlock();
        }
    } catch (error) {
        /* No Screen Orientation API here; rotating by hand still works. */
    }
    this.syncFullscreenButton();
};

AgpPlayer.prototype.syncFullscreenButton = function () {
    var active = !!(document.fullscreenElement || document.webkitFullscreenElement ||
        this.pseudoFullscreen);
    var button = this.shell.querySelector('#fullscreenToggle');
    button.innerHTML = AGP.icon(active ? 'compress' : 'expand', 23);
    button.setAttribute('aria-pressed', active ? 'true' : 'false');
    button.setAttribute('aria-label', active ? '離開全螢幕' : '全螢幕');
    this.shell.classList.toggle('is-fullscreen', active);
};

AgpPlayer.prototype.togglePip = async function () {
    if (!this.pipEnabled) { this.flash('子母畫面已關閉'); return; }
    var standardPip = document.pictureInPictureEnabled &&
        typeof this.video.requestPictureInPicture === 'function';
    var webkitPip = typeof this.video.webkitSupportsPresentationMode === 'function' &&
        typeof this.video.webkitSetPresentationMode === 'function' &&
        this.video.webkitSupportsPresentationMode('picture-in-picture');
    if (!standardPip && !webkitPip) {
        this.flash('此瀏覽器不支援子母畫面');
        return;
    }
    try {
        if (document.pictureInPictureElement) {
            await document.exitPictureInPicture();
        } else if (standardPip) {
            await this.video.requestPictureInPicture();
        } else {
            this.video.webkitSetPresentationMode(
                this.video.webkitPresentationMode === 'picture-in-picture' ? 'inline' : 'picture-in-picture');
        }
    } catch (error) {
        this.flash('無法開啟子母畫面');
    }
};

AgpPlayer.prototype.syncPipButton = function () {
    var button = this.shell.querySelector('#pipToggle');
    if (button) { button.hidden = !this.pipEnabled; }
};

/* --- menus ---------------------------------------------------------------- */

var MENU_TITLES = {
    main: '設定',
    speed: '播放速度',
    brightness: BRIGHTNESS_LABEL,
    danmaku: '彈幕',
    'danmaku-opacity': '彈幕透明度',
    'danmaku-area': '彈幕顯示區域',
    aspect: '畫面比例',
    'opening-skip': '跳過片頭',
    pip: '子母畫面',
    shortcuts: '鍵盤快速鍵'
};

var MENU_PARENTS = {
    speed: 'main',
    brightness: 'main',
    danmaku: 'main',
    'danmaku-opacity': 'main',
    'danmaku-area': 'main',
    aspect: 'main',
    'opening-skip': 'main',
    pip: 'main',
    shortcuts: 'main'
};

AgpPlayer.prototype.toggleSettings = function () {
    if (this.menuView && this.menuView !== 'episodes') {
        this.closeMenus();
    } else {
        this.openSettings('main');
    }
};

AgpPlayer.prototype.openSettings = function (view) {
    this.episodeMenu.hidden = true;
    this.menuView = view;
    this.shell.querySelector('#settingsToggle').classList.add('active');
    this.setMenuExpanded('#settingsToggle', true);
    this.setMenuExpanded('#episodeChip', false);
    /* The shortcut sheet is a two-column grid half again as wide as a settings
       list, and its <kbd> chips are styled per view rather than per menu. */
    this.settingsMenu.className = 'desktop-player-menu ' +
        (view === 'shortcuts' ? 'shortcut-menu' : 'settings-menu');
    this.settingsMenu.hidden = false;
    this.settingsMenu.innerHTML = this.renderMenu(view);
    this.showControls();
    clearTimeout(this.idleTimer);

    var self = this;
    var back = this.settingsMenu.querySelector('.desktop-player-menu-back');
    if (back) {
        back.addEventListener('click', function () { self.openSettings(MENU_PARENTS[view] || 'main'); });
    }
    this.settingsMenu.querySelectorAll('[data-view]').forEach(function (button) {
        button.addEventListener('click', function () { self.openSettings(button.dataset.view); });
    });
    this.settingsMenu.querySelectorAll('[data-set]').forEach(function (button) {
        button.addEventListener('click', function () {
            self.applySetting(button.dataset.set, button.dataset.value);
        });
    });
    this.settingsMenu.querySelectorAll('[data-menu-action]').forEach(function (button) {
        button.addEventListener('click', function () {
            self.togglePip();
            self.closeMenus();
        });
    });

    /* The menus are emitted before the control bar, so without this the first
       row is nine Shift+Tabs backwards from the gear that opened it. Every
       render tears out the row that was focused, so a sub-view has to catch
       focus too, or it falls through to <body> and the viewer loses the sheet.
       applySetting() still moves it back to the row that was used. */
    var landing = this.settingsMenu.querySelector('button.active') ||
        this.settingsMenu.querySelector('.desktop-player-menu-back') ||
        this.settingsMenu.querySelector('button');
    if (landing) { landing.focus(); }
};

AgpPlayer.prototype.renderMenu = function (view) {
    var self = this;
    var rows = '';

    function row(label, value, attrs) {
        return '<button type="button" ' + attrs + '><span>' + AGP.escapeHtml(label) + '</span>' +
            '<span class="desktop-player-setting-value">' + AGP.escapeHtml(value) +
            AGP.icon('chevronRight', 15) + '</span></button>';
    }

    function choice(label, active, attrs) {
        /* The tick is an icon, and every icon() output is aria-hidden, so the
           chosen row needs to say so itself. */
        return '<button type="button" class="' + (active ? 'active' : '') + '"' +
            (active ? ' aria-current="true"' : '') + ' ' + attrs + '>' +
            '<span>' + AGP.escapeHtml(label) + '</span>' + (active ? AGP.icon('check', 15) : '') + '</button>';
    }

    if (view === 'main') {
        rows += row('播放速度', this.rate === 1 ? '正常' : this.rate + '×', 'data-view="speed"');
        rows += row('彈幕', this.danmakuEnabled ? '開啟' : '關閉', 'data-view="danmaku"');
        rows += row('彈幕透明度', this.danmakuOpacity + '%', 'data-view="danmaku-opacity"');
        rows += row('彈幕顯示區域', (DANMAKU_AREAS.filter(function (area) {
            return area.value === self.danmakuArea;
        })[0] || DANMAKU_AREAS[0]).label, 'data-view="danmaku-area"');
        rows += row('畫面比例', (ASPECT_MODES.filter(function (mode) {
            return mode.key === self.aspectMode;
        })[0] || ASPECT_MODES[0]).label, 'data-view="aspect"');
        rows += row('跳過片頭', (OPENING_SKIP_MODES.filter(function (mode) {
            return mode.value === self.skipMode;
        })[0] || OPENING_SKIP_MODES[0]).label, 'data-view="opening-skip"');
        rows += row('子母畫面', this.pipEnabled ? '開啟' : '關閉', 'data-view="pip"');
        rows += row(BRIGHTNESS_LABEL, Math.round(this.brightness * 100) + '%', 'data-view="brightness"');
        rows += row('鍵盤快速鍵', '', 'data-view="shortcuts"');
    } else if (view === 'speed') {
        rows = PLAYBACK_RATES.map(function (rate) {
            return choice(rate === 1 ? '正常' : rate + '×', self.rate === rate,
                'data-set="speed" data-value="' + rate + '"');
        }).join('');
    } else if (view === 'danmaku') {
        rows = [true, false].map(function (on) {
            return choice(on ? '開啟' : '關閉', self.danmakuEnabled === on,
                'data-set="danmaku" data-value="' + (on ? '1' : '0') + '"');
        }).join('');
        if (!this.videoData.danmu) {
            rows += '<p class="desktop-player-menu-note">這一集沒有彈幕檔，開啟後畫面不會有變化。</p>';
        }
    } else if (view === 'danmaku-opacity') {
        rows = DANMAKU_OPACITIES.map(function (value) {
            return choice(value + '%', self.danmakuOpacity === value,
                'data-set="danmaku-opacity" data-value="' + value + '"');
        }).join('');
    } else if (view === 'danmaku-area') {
        rows = DANMAKU_AREAS.map(function (area) {
            return choice(area.label, self.danmakuArea === area.value,
                'data-set="danmaku-area" data-value="' + area.value + '"');
        }).join('');
    } else if (view === 'brightness') {
        rows = BRIGHTNESS_LEVELS.map(function (value) {
            return choice(value + '%', Math.round(self.brightness * 100) === value,
                'data-set="brightness" data-value="' + value + '"');
        }).join('');
        rows += '<p class="desktop-player-menu-note">' + (NATIVE
            ? '這會直接調整裝置的螢幕亮度。'
            : '這會調暗播放畫面本身；瀏覽器無法變更裝置的螢幕亮度。') + '</p>';
    } else if (view === 'aspect') {
        rows = ASPECT_MODES.map(function (mode) {
            return choice(mode.label, self.aspectMode === mode.key,
                'data-set="aspect" data-value="' + mode.key + '"');
        }).join('');
    } else if (view === 'opening-skip') {
        rows = OPENING_SKIP_MODES.map(function (mode) {
            return choice(mode.label, self.skipMode === mode.value,
                'data-set="opening-skip" data-value="' + mode.value + '"');
        }).join('');
        rows += '<p class="desktop-player-menu-note">彈幕需有多則相近且不同時間的留言才會提供跳過建議。</p>';
    } else if (view === 'pip') {
        rows = [true, false].map(function (enabled) {
            return choice(enabled ? '開啟' : '關閉', self.pipEnabled === enabled,
                'data-set="pip" data-value="' + (enabled ? '1' : '0') + '"');
        }).join('');
        if (this.pipEnabled) {
            rows += '<button type="button" data-menu-action="pip"><span>' +
                (document.pictureInPictureElement === this.video ||
                    this.video.webkitPresentationMode === 'picture-in-picture'
                    ? '離開子母畫面' : '進入子母畫面') + '</span></button>';
        }
    } else if (view === 'shortcuts') {
        rows = '<dl>' + SHORTCUTS.map(function (item) {
            return '<dt>' + item.keys.map(function (key) {
                return '<kbd>' + AGP.escapeHtml(key) + '</kbd>';
            }).join(' ') + '</dt><dd>' + AGP.escapeHtml(item.label) + '</dd>';
        }).join('') + '</dl>';
    }

    var isRoot = view === 'main';
    return '<header>' +
        (isRoot ? '' : '<button class="desktop-player-menu-back" type="button" aria-label="返回">' +
            AGP.icon('chevronLeft', 17) + '</button>') +
        '<strong>' + AGP.escapeHtml(MENU_TITLES[view] || '設定') + '</strong>' +
        '</header><div>' + rows + '</div>';
};

AgpPlayer.prototype.applySetting = function (key, value) {
    var from = this.menuView;
    switch (key) {
        case 'speed':
            this.rate = Number(value);
            this.video.playbackRate = this.rate;
            writeStore('agp-rate', this.rate);
            this.flash('播放速度 ' + (this.rate === 1 ? '正常' : this.rate + '×'));
            break;
        case 'danmaku':
            this.setDanmaku(value === '1');
            break;
        case 'danmaku-opacity':
            this.danmakuOpacity = Number(value);
            this.applyDanmakuStyle();
            break;
        case 'danmaku-area':
            this.danmakuArea = value;
            this.applyDanmakuStyle();
            break;
        case 'brightness':
            this.setBrightness(Number(value) / 100);
            break;
        case 'aspect':
            this.aspectMode = value;
            this.applyAspect();
            this.flash((ASPECT_MODES.filter(function (mode) { return mode.key === value; })[0] || {}).label || '');
            break;
        case 'opening-skip':
            this.skipMode = value;
            writeStore('agp-opening-skip', value);
            this.loadOpeningSkip();
            this.syncSkipButton();
            break;
        case 'pip':
            this.pipEnabled = value === '1';
            writeStore('agp-pip-enabled', value);
            this.syncPipButton();
            if (!this.pipEnabled && document.pictureInPictureElement === this.video) {
                document.exitPictureInPicture().catch(function () { });
            } else if (!this.pipEnabled && this.video.webkitPresentationMode === 'picture-in-picture') {
                this.video.webkitSetPresentationMode('inline');
            }
            break;
        default: break;
    }
    this.openSettings(MENU_PARENTS[from] || 'main');
    var resumed = this.settingsMenu.querySelector('[data-view="' + from + '"]');
    if (resumed) { resumed.focus(); }
};

AgpPlayer.prototype.openEpisodeMenu = function () {
    var self = this;
    if (this.menuView === 'episodes') {
        this.closeMenus();
        return;
    }
    this.settingsMenu.hidden = true;
    this.shell.querySelector('#settingsToggle').classList.remove('active');
    this.setMenuExpanded('#settingsToggle', false);
    this.setMenuExpanded('#episodeChip', true);
    this.menuView = 'episodes';
    this.episodeMenu.hidden = false;
    clearTimeout(this.idleTimer);

    var sorted = this.series.slice().sort(function (a, b) { return episodeNumber(a) - episodeNumber(b); });
    this.episodeMenu.innerHTML = '<header><strong>' + AGP.escapeHtml(this.videoData.anime_name) +
        '</strong><span>' + sorted.length + ' 集</span></header><div>' +
        sorted.map(function (video) {
            var current = String(video.sn) === String(self.videoData.sn);
            return '<button type="button" class="' + (current ? 'active' : '') + '"' +
                (current ? ' aria-current="true"' : '') + ' data-sn="' +
                AGP.escapeHtml(video.sn) + '"><time>' + AGP.escapeHtml(episodeLabel(video)) + '</time>' +
                '<span>' + AGP.escapeHtml(video.title || video.anime_name) + '</span>' +
                (current ? AGP.icon('play', 16) : '') + '</button>';
        }).join('') + '</div>';

    this.episodeMenu.querySelectorAll('[data-sn]').forEach(function (button) {
        button.addEventListener('click', function () {
            var target = self.series.filter(function (video) {
                return String(video.sn) === button.dataset.sn;
            })[0];
            if (target) { window.location.href = watchUrl(target); }
        });
    });
    this.showControls();

    var current = this.episodeMenu.querySelector('button.active') ||
        this.episodeMenu.querySelector('button');
    if (current) { current.focus(); }
};

AgpPlayer.prototype.closeMenus = function () {
    var opener = this.menuView === 'episodes' ? '#episodeChip' : '#settingsToggle';
    var wasFocused = this.settingsMenu.contains(document.activeElement) ||
        this.episodeMenu.contains(document.activeElement);
    this.menuView = null;
    this.settingsMenu.hidden = true;
    this.episodeMenu.hidden = true;
    var settingsButton = this.shell.querySelector('#settingsToggle');
    if (settingsButton) { settingsButton.classList.remove('active'); }
    this.setMenuExpanded('#settingsToggle', false);
    this.setMenuExpanded('#episodeChip', false);
    /* Hiding the menu the viewer was standing in would drop focus on the
       document; hand it back to the button that opened it. */
    if (wasFocused) {
        var button = this.shell.querySelector(opener);
        if (button) { button.focus(); }
    }
    this.armIdleTimer();
};

AgpPlayer.prototype.setMenuExpanded = function (selector, open) {
    var button = this.shell.querySelector(selector);
    if (button) { button.setAttribute('aria-expanded', open ? 'true' : 'false'); }
};

/* Inside a menu the arrows walk the rows; left to reach the page shortcuts
   they would change the volume instead. */
AgpPlayer.prototype.wireMenuKeys = function (menu) {
    menu.addEventListener('keydown', function (event) {
        var step = event.key === 'ArrowDown' ? 1 : (event.key === 'ArrowUp' ? -1 : 0);
        if (!step && event.key !== 'Home' && event.key !== 'End') { return; }
        var rows = Array.prototype.slice.call(menu.querySelectorAll('button'));
        if (!rows.length) { return; }
        var index = rows.indexOf(document.activeElement);
        var next;
        if (event.key === 'Home') {
            next = 0;
        } else if (event.key === 'End') {
            next = rows.length - 1;
        } else {
            next = index === -1 ? 0 : (index + step + rows.length) % rows.length;
        }
        rows[next].focus();
        event.preventDefault();
        event.stopPropagation();
    });
};

/* --- episode navigation --------------------------------------------------- */

AgpPlayer.prototype.neighbour = function (direction) {
    var self = this;
    var sorted = this.series.slice().sort(function (a, b) { return episodeNumber(a) - episodeNumber(b); });
    var index = -1;
    sorted.forEach(function (video, i) {
        if (String(video.sn) === String(self.videoData.sn)) { index = i; }
    });
    if (index === -1) { return null; }
    return sorted[index + direction] || null;
};

AgpPlayer.prototype.goRelative = function (direction) {
    var target = this.neighbour(direction);
    if (!target) {
        this.flash(direction > 0 ? '已是最後一集' : '已是第一集');
        return;
    }
    window.location.href = watchUrl(target);
};

AgpPlayer.prototype.offerNextEpisode = function () {
    var self = this;
    var next = this.neighbour(1);
    if (!next) { return; }

    var remaining = NEXT_EPISODE_COUNTDOWN;
    this.nextBox.hidden = false;
    this.nextBox.innerHTML = '<p>即將播放下一集</p><strong>' +
        AGP.escapeHtml(episodeLabel(next) + ' · ' + (next.title || next.anime_name)) + '</strong>' +
        '<div class="player-next-actions">' +
        '<button type="button" class="is-primary" data-next="go">立即播放' +
        (this.autoNext ? ' (' + remaining + ')' : '') + '</button>' +
        '<button type="button" class="is-ghost" data-next="cancel">取消</button></div>';

    var go = this.nextBox.querySelector('[data-next="go"]');
    go.addEventListener('click', function () {
        window.location.href = watchUrl(next);
    });
    this.nextBox.querySelector('[data-next="cancel"]').addEventListener('click', function () {
        self.cancelNextEpisode();
        self.showControls();
        self.shell.querySelector('#playToggle').focus();
    });

    if (!this.autoNext) { return; }

    clearInterval(this.nextTimer);
    this.nextTimer = setInterval(function () {
        remaining -= 1;
        if (remaining <= 0) {
            clearInterval(self.nextTimer);
            window.location.href = watchUrl(next);
            return;
        }
        /* Only the number moves: rebuilding the card every second destroyed
           whichever button the viewer had tabbed onto. */
        go.textContent = '立即播放 (' + remaining + ')';
    }, 1000);
};

AgpPlayer.prototype.cancelNextEpisode = function () {
    clearInterval(this.nextTimer);
    if (this.nextBox) { this.nextBox.hidden = true; }
};

/* --- keyboard ------------------------------------------------------------- */

AgpPlayer.prototype.handleKey = function (event) {
    var target = event.target;
    if (target && (target.tagName === 'INPUT' || target.tagName === 'TEXTAREA' || target.tagName === 'SELECT' ||
        target.isContentEditable)) {
        return;
    }
    if (event.metaKey || event.ctrlKey || event.altKey) { return; }

    var video = this.video;
    var key = event.key;

    /* Space and Enter belong to whatever the viewer has focused: taking them
       globally left no button on the page pressable with the keyboard. */
    if ((key === ' ' || key === 'Enter') && target && target.closest &&
        target.closest('button, [role="button"], summary, a[href], label')) {
        return;
    }
    /* The keys that scroll a page only drive the player while the player, or
       nothing in particular, holds focus — otherwise the episode grid and the
       rails below it cannot be reached with the normal scroll keys. */
    if (PAGE_SCROLL_KEYS.indexOf(key) !== -1 && target && target !== document.body &&
        !this.shell.contains(target)) {
        return;
    }

    var handled = true;

    switch (key) {
        case ' ':
        case 'k': case 'K': this.toggle(); break;
        case 'ArrowLeft': this.nudge(-5); break;
        case 'ArrowRight': this.nudge(5); break;
        case 'j': case 'J': this.nudge(-SKIP_SECONDS); break;
        case 'l': case 'L': this.nudge(SKIP_SECONDS); break;
        case 'ArrowUp':
            video.volume = Math.min(1, video.volume + 0.05);
            this.flash('音量 ' + Math.round(video.volume * 100) + '%');
            break;
        case 'ArrowDown':
            video.volume = Math.max(0, video.volume - 0.05);
            this.flash('音量 ' + Math.round(video.volume * 100) + '%');
            break;
        case 'm': case 'M': this.toggleMute(); break;
        case 'f': case 'F': this.toggleFullscreen(); break;
        case 'd': case 'D': this.setDanmaku(!this.danmakuEnabled); break;
        case 'i': case 'I': this.togglePip(); break;
        case '<': case ',': this.stepRate(-1); break;
        case '>': case '.': this.stepRate(1); break;
        case 'Home': video.currentTime = 0; break;
        case 'End': if (video.duration) { video.currentTime = this.clampSeek(this.playableDuration()); } break;
        case '?': this.openSettings('shortcuts'); break;
        case 'Escape':
            this.closeMenus();
            this.cancelNextEpisode();
            /* Real fullscreen leaves on Escape by itself; the stand-in has to be
               told, and Escape is the key people already reach for. */
            if (this.pseudoFullscreen) { this.setPseudoFullscreen(false); }
            handled = false;
            break;
        default: handled = false;
    }

    if (handled) {
        event.preventDefault();
        this.showControls();
    }
};

AgpPlayer.prototype.stepRate = function (direction) {
    var index = PLAYBACK_RATES.indexOf(this.rate);
    if (index === -1) { index = PLAYBACK_RATES.indexOf(1); }
    var next = PLAYBACK_RATES[Math.min(PLAYBACK_RATES.length - 1, Math.max(0, index + direction))];
    this.applySettingRate(next);
};

AgpPlayer.prototype.applySettingRate = function (rate) {
    this.rate = rate;
    this.video.playbackRate = rate;
    writeStore('agp-rate', rate);
    this.flash('播放速度 ' + (rate === 1 ? '正常' : rate + '×'));
};

/* --- page ----------------------------------------------------------------- */

var page = {
    player: null,
    videoData: null,
    series: [],
    info: null,
    danmaku: [],
    times: {}
};

var toast = AGP.toast;

function renderTitleBar(video, series, info) {
    var host = document.getElementById('watchTitleBar');
    if (!host) { return; }
    var groups = officialGroups(info, video);
    var total = groups.length ? countEpisodes(groups) : series.length;
    /* 這裡的片名是官方的作品名, 片庫用的是資料夾名, 兩個都記下來收藏頁才對得上.
       封面也一起存 —— 收藏的作品硬碟上不一定有檔, 沒有封面就只剩一塊底色 */
    var favEntry = {
        name: seriesName(info, video),
        alias: video.anime_name,
        sn: video.sn,
        res: video.resolution,
        cover: (info && info.cover) || ''
    };
    var favourite = AGP.favourites.has(favEntry.name);

    host.innerHTML = '<div class="watch-titlebar-main">' +
        '<h1>' + AGP.escapeHtml(seriesName(info, video)) +
        (video.resolution ? '<span class="watch-rating">' + AGP.escapeHtml(video.resolution) + 'P</span>' : '') +
        '</h1>' +
        '<p class="watch-subtitle">' +
        '<span>' + AGP.escapeHtml(hereLabel(info, video)) + '</span>' +
        '<span>' + AGP.icon('list', 14) + '共 ' + total + ' 集</span>' +
        (video.timestamp ? '<span>' + AGP.icon('clock', 14) +
            AGP.dayLabel(video.timestamp).title + ' ' + AGP.clockOf(video.timestamp) + '</span>' : '') +
        (video.danmu ? '<span>' + AGP.icon('danmaku', 14) + '有彈幕</span>' : '') +
        '</p></div>' +
        '<button class="watch-subscribe' + (favourite ? ' is-on' : '') + '" type="button" id="favButton">' +
        AGP.icon('heart', 15) + '<span>' + (favourite ? '已收藏' : '收藏') + '</span></button>';

    document.getElementById('favButton').addEventListener('click', function () {
        favourite = !favourite;
        if (favourite) { AGP.favourites.add(favEntry); }
        else { AGP.favourites.remove(favEntry.name); }
        this.classList.toggle('is-on', favourite);
        this.querySelector('span').textContent = favourite ? '已收藏' : '收藏';
    });
}

function episodeChipHtml(item, video, times) {
    var entry = times[String(item.sn)];
    var current = String(item.sn) === String(video.sn);
    var classes = ['watch-episode-btn'];
    if (current) { classes.push('is-current'); }
    if (entry && (entry.ended || Number(entry.time) > 0)) { classes.push('is-watched'); }
    var label = String(item.episode === undefined || item.episode === null ? '' : item.episode).trim() || '單集';

    if (item.local === false && !current) {
        /* 還沒下載的集數照樣擺出來 —— 點下去排一個單集任務然後邊看邊下載,
           跟片單那張詳情卡上的那顆按鈕是同一件事 */
        classes.push('is-remote');
        return '<button class="' + classes.join(' ') + '" type="button" data-stream="' +
            AGP.escapeHtml(item.sn) + '" title="尚未下載，點一下邊看邊下載">' +
            AGP.escapeHtml(label) + '</button>';
    }
    return '<a class="' + classes.join(' ') + '" href="' + AGP.escapeHtml(watchUrl(item)) +
        '" title="' + AGP.escapeHtml(item.title || item.anime_name) + '">' +
        AGP.escapeHtml(label) + '</a>';
}

function renderEpisodeGrid(video, series, times, info) {
    var host = document.getElementById('episodeGrid');
    if (!host) { return; }
    var groups = officialGroups(info, video);
    if (!groups.length) {
        // 官方資料查不到的時候, 手上有幾集就擺幾集
        groups = [{ name: '', episodes: series.slice().sort(function (a, b) {
            return episodeNumber(a) - episodeNumber(b);
        }) }];
    }
    var multi = groups.length > 1;

    host.innerHTML = '<div class="watch-episodes-head"><h2>選集</h2>' +
        '<span>共 ' + countEpisodes(groups) + ' 集</span></div>' +
        groups.map(function (group) {
            return (multi && group.name
                ? '<h3 class="watch-episodes-group">' + AGP.escapeHtml(group.name) + '</h3>' : '') +
                '<div class="watch-episode-grid">' + group.episodes.map(function (item) {
                    return episodeChipHtml(item, video, times);
                }).join('') + '</div>';
        }).join('');
}


/* 排一個單集任務, 然後帶著 streaming=1 過去. 排不進去就別跳 —— 跳過去只會讓人
   對著一個永遠不會開始的播放器等 */
async function streamEpisode(videoSn, resolution) {
    try {
        var response = await fetch('./manualTask', {
            method: 'POST',
            headers: { 'Content-Type': 'application/json;charset=utf-8' },
            body: JSON.stringify({
                sn: videoSn,
                resolution: String(resolution || 1080),
                mode: 'single',
                thread: 1,
                classify: true,
                danmu: true
            })
        });
        if (!response.ok) { throw response.status; }
    } catch (status) {
        toast(status === 401 || status === 403 ? '需要管理員權限才能下載。' : '加入下載失敗。');
        return;
    }
    window.location.href = './watch?id=' + encodeURIComponent(videoSn) + '&streaming=1';
}


function wireEpisodeGrid() {
    var host = document.getElementById('episodeGrid');
    if (!host) { return; }
    /* 掛在容器上, 重畫集數列不必重掛 */
    host.addEventListener('click', function (event) {
        var button = event.target.closest('[data-stream]');
        if (!button) { return; }
        event.preventDefault();
        button.disabled = true;
        streamEpisode(button.getAttribute('data-stream'),
            page.videoData && page.videoData.resolution);
    });
}

function renderInfoCard(video, series, info) {
    var host = document.getElementById('animeInfo');
    if (!host) { return; }
    var newest = series.reduce(function (best, item) {
        return (item.timestamp || 0) > (best.timestamp || 0) ? item : best;
    }, series[0] || video);
    var fileName = String(video.path || '').split(/[\\/]/).pop();
    var title = (info && info.title) || video.anime_name;
    var groups = officialGroups(info, video);
    var total = groups.length ? countEpisodes(groups) : series.length;
    var tags = (info && info.tags && info.tags.length) ? info.tags : [];

    function field(term, value) {
        return '<div><dt>' + AGP.escapeHtml(term) + '</dt><dd>' + AGP.escapeHtml(value) + '</dd></div>';
    }

    function tag(text) {
        return '<span class="watch-tag">' + AGP.escapeHtml(text) + '</span>';
    }

    host.innerHTML =
        '<div class="watch-info-cover" style="background:' + AGP.artFor(title) + '">' +
        '<span class="agp-card-art-glyph">' + AGP.escapeHtml(AGP.initials(title)) + '</span>' +
        /* 官方封面是整部作品那張直式的圖. 沒有才退回單集的截圖 —— 隨便一格畫面
           當封面, 看起來就像截圖截歪了 */
        (info && info.cover
            ? '<img class="agp-art-img" alt="" loading="lazy" src="' + AGP.escapeHtml(info.cover) + '">'
            : thumbImg(video)) +
        '</div>' +
        '<div class="watch-info-body">' +
        '<h2>' + AGP.escapeHtml(title) + '</h2>' +
        '<dl class="watch-info-meta">' +
        (info && info.seasonStart ? field('首播', info.seasonStart) : '') +
        (info && info.director ? field('導演', info.director) : '') +
        (info && info.publisher ? field('代理商', info.publisher) : '') +
        (info && info.score ? field('評分', info.score) : '') +
        (info && info.popular ? field('人氣', info.popular) : '') +
        field('集數', total + ' 集，目前為 ' + hereLabel(info, video)) +
        (video.resolution ? field('畫質', video.resolution + 'P') : '') +
        field('彈幕', video.danmu ? '支援' : '此集無彈幕檔') +
        (newest.timestamp ? field('最後更新', new Date(newest.timestamp * 1000).toLocaleString('zh-TW')) : '') +
        field('來源', video.source || '本機片庫') +
        (fileName ? field('檔案', fileName) : '') +
        '</dl>' +
        '<div class="watch-tags">' +
        (tags.length ? tags.map(tag).join('') : tag(video.source || '本機片庫')) +
        (video.resolution ? tag(video.resolution + 'P') : '') +
        (video.danmu ? tag('彈幕') : '') +
        tag(total + ' 集') +
        '</div>' +
        /* 動畫瘋自己的作品介紹. 以前這裡是一段自己編的話, 講的還是這個網站怎麼
           播影片, 而不是這部作品在演什麼 */
        '<p class="watch-info-desc is-clamped">' + (info && info.content
            ? AGP.escapeHtml(info.content)
            : '《' + AGP.escapeHtml(video.anime_name) + '》目前收錄 ' + series.length +
              ' 集，由 aniGamerPlus+ 直接從本機片庫串流播放，無須再次下載。' +
              (video.danmu ? '本集附有彈幕軌，可在播放器右下角的設定中調整透明度與顯示區域。' : '')) +
        '</p>' +
        '<button class="watch-info-more" type="button" hidden>展開</button>' +
        '</div>';
    clampInfoDesc(host);
}


function clampInfoDesc(host) {
    /* 很短的介紹不該挂一顆「展開」在下面, 所以按鈕要等量完才決定露不露 */
    var desc = host.querySelector('.watch-info-desc');
    var more = host.querySelector('.watch-info-more');
    if (!desc || !more) { return; }
    if (desc.scrollHeight <= desc.clientHeight + 2) {
        desc.classList.remove('is-clamped');
        return;
    }
    more.hidden = false;
    more.addEventListener('click', function () {
        var folded = desc.classList.toggle('is-clamped');
        more.textContent = folded ? '展開' : '收合';
    });
}

function renderDanmakuList(rows) {
    var host = document.getElementById('danmakuList');
    if (!host) { return; }
    if (!rows.length) {
        host.innerHTML = '<p class="watch-side-empty">這一集沒有彈幕。</p>';
        return;
    }
    host.innerHTML = rows.map(function (row, index) {
        /* A popular episode carries thousands of these. One tab stop for the
           whole list, walked with the arrow keys, keeps the library rail below
           the sidebar reachable. */
        return '<button class="danmaku-row" type="button" tabindex="' + (index ? '-1' : '0') +
            '" data-time="' + row.time + '" data-index="' + index + '">' +
            '<time>' + AGP.formatClock(row.time) + '</time><span>' + AGP.escapeHtml(row.text) + '</span></button>';
    }).join('');

    host.addEventListener('click', function (event) {
        var button = event.target.closest('.danmaku-row');
        if (!button || !page.player) { return; }
        page.player.video.currentTime = Number(button.dataset.time);
        page.player.showControls();
    });

    host.addEventListener('keydown', function (event) {
        var step = event.key === 'ArrowDown' ? 1 : (event.key === 'ArrowUp' ? -1 : 0);
        var focused = document.activeElement;
        if (!step || !focused || !focused.classList.contains('danmaku-row')) { return; }
        var all = host.querySelectorAll('.danmaku-row');
        var target = all[Math.min(all.length - 1, Math.max(0, Number(focused.dataset.index) + step))];
        if (!target) { return; }
        focusDanmakuRow(target);
        event.preventDefault();
    });

    var summary = document.getElementById('danmakuCount');
    if (summary) { summary.textContent = rows.length + ' 則'; }
}

/* The list's single tab stop travels: to the row the reader walked to, or to
   the line that is playing while they are elsewhere on the page. */
function setDanmakuTabStop(row) {
    var host = row && row.parentElement;
    if (!host) { return; }
    var current = host.querySelector('.danmaku-row[tabindex="0"]');
    if (current && current !== row) { current.tabIndex = -1; }
    row.tabIndex = 0;
}

function focusDanmakuRow(row) {
    setDanmakuTabStop(row);
    row.focus();
}

/* Keeping the list pinned to playback is the whole point of the panel, but a
   scroll on every timeupdate fights the user — only move when the row changes
   and the panel is the visible one. */
var lastLiveIndex = -1;

function syncDanmakuList(currentTime) {
    var host = document.getElementById('danmakuList');
    if (!host || !host.parentElement.classList.contains('is-active') || !page.danmaku.length) { return; }

    var index = -1;
    for (var i = 0; i < page.danmaku.length; i++) {
        if (page.danmaku[i].time <= currentTime) { index = i; } else { break; }
    }
    if (index === lastLiveIndex) { return; }
    lastLiveIndex = index;

    var previous = host.querySelector('.danmaku-row.is-live');
    if (previous) {
        previous.classList.remove('is-live');
        previous.removeAttribute('aria-current');
    }
    if (index < 0) { return; }
    var row = host.querySelector('[data-index="' + index + '"]');
    if (row) {
        row.classList.add('is-live');
        row.setAttribute('aria-current', 'true');
        if (!host.contains(document.activeElement)) { setDanmakuTabStop(row); }
        /* scrollIntoView() walks up to the document, so following the live
           comment dragged the whole page -- and the player with it -- a few
           lines every second. Scroll the panel's own box, and only when the row
           has actually left it. The list itself is display:contents and has no
           box to measure or to scroll. */
        var scroller = host.closest('.watch-side-panel');
        if (!scroller) { return; }
        var rowBox = row.getBoundingClientRect();
        var box = scroller.getBoundingClientRect();
        /* Land it a line inside the edge, so the comment after this one is
           already on screen. */
        var margin = rowBox.height;
        if (rowBox.top < box.top + margin) {
            scroller.scrollTop += rowBox.top - box.top - margin;
        } else if (rowBox.bottom > box.bottom - margin) {
            scroller.scrollTop += rowBox.bottom - box.bottom + margin;
        }
    }
}

function renderAdvancedPanel(player) {
    var host = document.getElementById('advancedPanel');
    if (!host) { return; }

    host.innerHTML =
        '<div class="watch-setting-row"><label for="setAspect">畫面比例</label>' +
        '<select id="setAspect">' + ASPECT_MODES.map(function (mode) {
            return '<option value="' + mode.key + '"' + (player.aspectMode === mode.key ? ' selected' : '') +
                '>' + mode.label + '</option>';
        }).join('') + '</select></div>' +
        '<div class="watch-setting-row"><label for="setRate">播放速度</label>' +
        '<select id="setRate">' + PLAYBACK_RATES.map(function (rate) {
            return '<option value="' + rate + '"' + (player.rate === rate ? ' selected' : '') +
                '>' + (rate === 1 ? '正常' : rate + '×') + '</option>';
        }).join('') + '</select></div>' +
        '<div class="watch-setting-row"><label for="setDanmakuOpacity">彈幕透明度</label>' +
        '<input id="setDanmakuOpacity" type="range" min="10" max="100" step="5" value="' +
        player.danmakuOpacity + '"><output id="opacityOut">' + player.danmakuOpacity + '%</output></div>' +
        '<div class="watch-setting-row"><label for="setDanmakuArea">彈幕區域</label>' +
        '<select id="setDanmakuArea">' + DANMAKU_AREAS.map(function (area) {
            return '<option value="' + area.value + '"' + (player.danmakuArea === area.value ? ' selected' : '') +
                '>' + area.label + '</option>';
        }).join('') + '</select></div>' +
        '<div class="watch-setting-row"><label for="setBrightness">畫面亮度</label>' +
        '<input id="setBrightness" type="range" min="20" max="100" step="5" value="' +
        Math.round(player.brightness * 100) + '"><output id="brightnessOut">' +
        Math.round(player.brightness * 100) + '%</output></div>' +
        '<div class="watch-setting-row"><label for="setAutoNext">自動播放</label>' +
        '<select id="setAutoNext">' +
        '<option value="1"' + (player.autoNext ? ' selected' : '') + '>播完自動下一集</option>' +
        '<option value="0"' + (player.autoNext ? '' : ' selected') + '>停在片尾</option>' +
        '</select></div>' +
        '<p class="watch-setting-note">設定會保存在這個瀏覽器，下次開啟時自動套用。</p>' +
        '<p class="watch-setting-note">手機手勢：畫面右半邊上下滑動調音量、左半邊上下滑動調畫面亮度、' +
        '左右滑動快轉倒轉，左右兩側連點兩下可跳 10 秒。' +
        '（iOS 的系統音量與螢幕亮度只能由實體按鍵與控制中心變更，網頁無法代勞。）</p>';

    document.getElementById('setAspect').addEventListener('change', function () {
        player.aspectMode = this.value;
        player.applyAspect();
    });
    document.getElementById('setRate').addEventListener('change', function () {
        player.applySettingRate(Number(this.value));
    });
    document.getElementById('setDanmakuOpacity').addEventListener('input', function () {
        player.danmakuOpacity = Number(this.value);
        player.applyDanmakuStyle();
        document.getElementById('opacityOut').textContent = this.value + '%';
    });
    document.getElementById('setDanmakuArea').addEventListener('change', function () {
        player.danmakuArea = this.value;
        player.applyDanmakuStyle();
    });
    document.getElementById('setBrightness').addEventListener('input', function () {
        player.setBrightness(Number(this.value) / 100);
        document.getElementById('brightnessOut').textContent = this.value + '%';
    });
    document.getElementById('setAutoNext').addEventListener('change', function () {
        player.autoNext = this.value === '1';
        writeStore('agp-auto-next', player.autoNext ? '1' : '0');
    });
}

function wireSideTabs() {
    var tabs = document.querySelectorAll('.watch-side-tab');
    tabs.forEach(function (tab) {
        tab.addEventListener('click', function () {
            tabs.forEach(function (other) {
                other.classList.toggle('is-active', other === tab);
                other.setAttribute('aria-selected', other === tab ? 'true' : 'false');
            });
            document.querySelectorAll('.watch-side-panel').forEach(function (panel) {
                panel.classList.toggle('is-active', panel.id === tab.dataset.panel);
            });
            lastLiveIndex = -1;
        });
    });
}

function renderLibrary(videos, times, currentSn) {
    var host = document.getElementById('watchLibrary');
    if (!host) { return; }

    var recent = videos.slice().sort(function (a, b) {
        return (b.timestamp || 0) - (a.timestamp || 0);
    }).filter(function (video) { return String(video.sn) !== String(currentSn); }).slice(0, 18);

    if (!recent.length) {
        host.innerHTML = '';
        return;
    }

    var cards = recent.map(function (video) {
        var entry = times[String(video.sn)];
        var ratio = 0;
        if (entry && !entry.ended && Number(entry.time) > 0) {
            var total = Number(entry.duration) || 24 * 60;
            ratio = Math.min(0.98, Number(entry.time) / total);
        }
        return '<a class="agp-card" href="' + AGP.escapeHtml(watchUrl(video)) + '">' +
            '<span class="agp-card-art" style="background:' + AGP.artFor(video.anime_name) + '">' +
            '<span class="agp-card-art-glyph">' + AGP.escapeHtml(AGP.initials(video.anime_name)) + '</span>' +
            thumbImg(video) +
            '<span class="agp-card-ep">' + AGP.escapeHtml(episodeLabel(video)) + '</span>' +
            (video.timestamp ? '<span class="agp-card-badge">' + AGP.escapeHtml(AGP.clockOf(video.timestamp)) +
                '</span>' : '') +
            (ratio ? '<span class="agp-card-progress"><i style="width:' + (ratio * 100).toFixed(1) +
                '%"></i></span>' : '') +
            '</span>' +
            '<span class="agp-card-title">' + AGP.escapeHtml(video.anime_name) + '</span>' +
            '<span class="agp-card-meta"><span>' + AGP.escapeHtml(video.source || '本機片庫') + '</span></span>' +
            '</a>';
    }).join('');

    host.innerHTML = '<div class="agp-section-head"><h2>片庫最新更新</h2>' +
        '<a class="agp-section-more" href="./">回首頁 ' + AGP.icon('chevronRight', 13) + '</a></div>' +
        '<div class="agp-rail-wrap">' +
        '<button class="agp-rail-nav" data-dir="prev" type="button" aria-label="上一頁">' +
        AGP.icon('chevronLeft', 18) + '</button>' +
        '<div class="agp-rail">' + cards + '</div>' +
        '<button class="agp-rail-nav" data-dir="next" type="button" aria-label="下一頁">' +
        AGP.icon('chevronRight', 18) + '</button></div>';

    host.querySelectorAll('.agp-rail-wrap').forEach(AGP.wireRail);
}

/* 線上看沒帶集數時的入口. 以前這裡直接把人丟進最後下載的那一集 -- 那是猜的,
   而且猜錯的時候整頁就只剩一句「找不到這一集影片」. 攤開片庫讓人自己挑, 才是
   一個「線上看」分頁該有的樣子 */
function renderWatchIndex(videos, times) {
    document.title = '線上看 - aniGamerPlus+';
    var main = document.querySelector('.watch-page');
    if (main) { main.classList.add('is-index'); }

    var host = document.getElementById('watchLibrary');
    if (!host) { return; }

    if (!videos.length) {
        host.innerHTML = '<div class="agp-section-head"><h2>線上看</h2></div>' +
            '<p class="agp-empty">片庫是空的，請先到主控台加入追番清單。</p>';
        return;
    }

    /* 一部一張卡, 而不是一集一張: 片庫裡一部動畫十幾集, 攤平的話整頁都是同一個
       封面, 找東西反而更難 */
    var groups = {};
    var order = [];
    videos.forEach(function (video) {
        var key = video.anime_name || String(video.sn);
        if (!groups[key]) {
            groups[key] = [];
            order.push(key);
        }
        groups[key].push(video);
    });

    function newest(list) {
        return list.slice().sort(function (a, b) {
            var gap = (b.timestamp || 0) - (a.timestamp || 0);
            return gap || episodeNumber(b) - episodeNumber(a);
        })[0];
    }

    order.sort(function (a, b) {
        return (newest(groups[b]).timestamp || 0) - (newest(groups[a]).timestamp || 0);
    });

    var cards = order.map(function (key) {
        var episodes = groups[key];
        var target = newest(episodes);
        var entry = times[String(target.sn)];
        var ratio = 0;
        if (entry && !entry.ended && Number(entry.time) > 0) {
            var total = Number(entry.duration) || 24 * 60;
            ratio = Math.min(0.98, Number(entry.time) / total);
        }
        return '<a class="agp-card" href="' + AGP.escapeHtml(watchUrl(target)) + '">' +
            '<span class="agp-card-art" style="background:' + AGP.artFor(key) + '">' +
            '<span class="agp-card-art-glyph">' + AGP.escapeHtml(AGP.initials(key)) + '</span>' +
            thumbImg(target) +
            '<span class="agp-card-ep">' + AGP.escapeHtml(episodeLabel(target)) + '</span>' +
            '<span class="agp-card-badge">共 ' + episodes.length + ' 集</span>' +
            (ratio ? '<span class="agp-card-progress"><i style="width:' + (ratio * 100).toFixed(1) +
                '%"></i></span>' : '') +
            '</span>' +
            '<span class="agp-card-title">' + AGP.escapeHtml(key) + '</span>' +
            '<span class="agp-card-meta"><span>' +
            (target.timestamp ? AGP.escapeHtml(AGP.clockOf(target.timestamp)) : '本機片庫') +
            '</span></span>' +
            '</a>';
    }).join('');

    host.innerHTML = '<div class="agp-section-head"><h2>線上看</h2>' +
        '<span class="watch-index-count">共 ' + order.length + ' 部作品</span></div>' +
        '<div class="watch-index-grid">' + cards + '</div>';
}

function showFatal(message) {
    var shell = document.getElementById('playerShell');
    if (shell) {
        shell.classList.remove('is-custom-player');
        shell.innerHTML = '<p class="agp-empty" style="margin:0;border:0">' + AGP.escapeHtml(message) + '</p>';
    }
}

async function main() {
    var params = new URLSearchParams(window.location.search);
    var sn = params.get('id');

    wireSideTabs();

    var initial = await Promise.all([getVideoList(), getAllTimes()]);
    var list = initial[0];
    var videos = Array.isArray(list.videos) ? list.videos : [];
    var times = initial[1];
    page.times = times;

    if (!sn) {
        renderWatchIndex(videos, times);
        return;
    }

    var video = await fetchVideoData(sn);
    if (!video && await reloadIfStreaming(sn)) { return; }
    if (!video) {
        showFatal('找不到這一集影片，它可能已從片庫移除。');
        renderLibrary(videos, times, sn);
        return;
    }

    var series = await getVideoSeries(video);
    page.videoData = video;
    page.series = series;

    /* 不 await: 官方資料是拿來把畫面補好的, 不該擋著播放器開場 */
    var seriesInfo = fetchSeriesInfo(sn);

    document.title = video.anime_name + ' ' + episodeLabel(video) + ' - aniGamerPlus+';

    renderTitleBar(video, series, null);
    renderEpisodeGrid(video, series, times, null);
    renderInfoCard(video, series, null);
    wireEpisodeGrid();
    renderLibrary(videos, times, sn);

    seriesInfo.then(function (info) {
        if (!info) { return; }
        page.info = info;
        if (page.player) {
            page.player.seriesInfo = info;
            page.player.loadOpeningSkip();
        }
        /* 這一部作品的名字交給下一頁: 進度表裡只有 sn, 沒有這一步, 首頁的
           「繼續觀看」跟作品資訊就認不出看過的是哪一部 */
        AGP.rememberNames(AGP.namesFromSeries(info));
        renderTitleBar(video, page.series, info);
        renderEpisodeGrid(video, page.series, page.times, info);
        renderInfoCard(video, page.series, info);
    });

    var shell = document.getElementById('playerShell');
    page.player = new AgpPlayer(shell, {
        videoData: video,
        seriesInfo: page.info,
        series: series,
        onTimeUpdate: function (currentTime) { syncDanmakuList(currentTime); },
        onDanmakuLoaded: function (rows) {
            page.danmaku = rows;
            renderDanmakuList(rows);
        }
    });

    if (window.AgpActivityPlayer) { window.AgpActivityPlayer.connect(page.player); }

    renderAdvancedPanel(page.player);

    var resume = await getTime(sn);
    if (resume > 5) {
        page.player.video.currentTime = resume;
        page.player.flash('已從 ' + AGP.formatClock(resume) + ' 繼續播放');
    }
}

document.addEventListener('DOMContentLoaded', main);
