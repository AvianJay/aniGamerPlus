/* ---------------------------------------------------------------------------
   aniGamerPlus+ — 動畫瘋片單
   home.js draws what is on disk; this draws what is on 動畫瘋. The sections
   mirror the site's own front page — 本季新番, 更新時間表, 近期熱播, 最新上架,
   所有動畫 — and behind every card sits a detail sheet that lists the whole
   series, marks the episodes already downloaded, and can queue the rest.
   --------------------------------------------------------------------------- */
(function (global) {
    'use strict';

    var AGP = global.AGP;
    var dashboardApi = global.dashboardApi || {};

    var HASH_PREFIX = '#anime-';
    /* 名偵探柯南 carries 986 episodes in one group. Painting all of them costs
       far more than anybody reads before scrolling past, so a group opens short
       and grows only when asked. */
    var EPISODES_SHOWN = 120;
    var SEARCH_DEBOUNCE = 260;
    var SYNOPSIS_CLAMP = 140;
    var RESOLUTIONS = ['1080', '720', '540', '480', '360'];

    var state = {
        index: null,
        page: 1,
        pages: 1,
        total: 0,
        query: '',
        tag: '',
        sort: 'relevance',
        /* 片單來源. all 是動畫瘋加上插件提供的 (anime1.me 之類); 沒有插件來源時
           伺服器回的就只有動畫瘋, 跟以前一樣 */
        provider: 'all',
        /* /catalog/providers.json 那一份, 各來源宣告了哪些功能 */
        providers: [],
        weekday: 1,
        sheetSn: '',
        pushed: false,
        detail: null,
        /* 上次看到的那一集的 sn, 集數格子要用它標出「看到這裡」 */
        resumeSn: '',
        /* 用片名開 sheet 的時候順便帶來的那一集 videoSn, 用來查作品編號 */
        videoHint: '',
        expanded: {},
        synopsis: false,
        details: {},
        queued: {},
        lastPayload: null
    };

    function el(id) {
        return document.getElementById(id);
    }

    /* Download and sn_list writes are admin-only whenever the user system is
       on. Offering a button the server will refuse is worse than offering none. */
    function canDownload() {
        var info = dashboardApi.getServerInfoSnapshot ? dashboardApi.getServerInfoSnapshot() : null;
        if (!info || !info.user_control) { return true; }
        var user = dashboardApi.getCurrentUserSnapshot ? dashboardApi.getCurrentUserSnapshot() : null;
        return !!(user && user.role === 'admin');
    }

    async function getJson(url) {
        var response = await fetch(url);
        if (!response.ok) { throw response.status; }
        return response.json();
    }

    /* --- markup ------------------------------------------------------------ */

    /* The generated plate is what shows while the cover loads and what stays if
       巴哈 stops serving it: home.js drops any .agp-art-img that errors, which
       uncovers the plate again. */
    function coverArt(item) {
        return '<span class="agp-card-art-fill" style="background:' + AGP.artFor(item.title) + '"></span>' +
            '<span class="agp-card-art-glyph">' + AGP.escapeHtml(AGP.initials(item.title)) + '</span>' +
            (item.cover ? '<img class="agp-art-img" alt="" loading="lazy" src="' +
                AGP.escapeHtml(item.cover) + '">' : '');
    }

    /* Every card is a real link to #anime-<sn>, so it survives a middle click,
       a shared URL and the iOS app's back gesture. onClick() only takes over
       the plain left click. */
    function cardAttrs(item) {
        return ' href="' + HASH_PREFIX + AGP.escapeHtml(item.animeSn) +
            '" data-anime-sn="' + AGP.escapeHtml(item.animeSn) + '"';
    }

    /* 本季新番 ships the wide episode banner; the catalogue grids ship the 3:4
       ACG cover. Two card shapes rather than one letterboxed compromise. */
    function catalogCard(item) {
        return '<a class="agp-card"' + cardAttrs(item) + '>' +
            '<span class="agp-card-art">' + coverArt(item) +
            (item.volume ? '<span class="agp-card-ep">' + AGP.escapeHtml(item.volume) + '</span>' : '') +
            (item.popular ? '<span class="agp-card-badge">' + AGP.icon('eye', 12) + ' ' +
                AGP.escapeHtml(item.popular) + '</span>' : '') +
            '</span>' +
            '<span class="agp-card-title">' + AGP.escapeHtml(item.title) + '</span>' +
            '<span class="agp-card-meta"><span>' + AGP.escapeHtml(item.info) + '</span></span>' +
            '</a>';
    }

    /* home.js 認得觀看紀錄; 看過的作品把「看到第幾集」放在說明那一行 */
    function watchedLabel(item) {
        return AGP.watchedLabel ? AGP.watchedLabel(item.title) : '';
    }

    /* home.js 的 episodeLabel(): 純數字就是「第 N 集」, 有字就照原樣.
       這支是另一個 closure, 沒拿到就用同樣的規則自己算一份 */
    function episodeLabel(value) {
        if (AGP.episodeLabel) { return AGP.episodeLabel(value); }
        var text = String(value === undefined || value === null ? '' : value).trim();
        if (!text) { return '單集'; }
        return /^[0-9.]+$/.test(text) ? '第 ' + text + ' 集' : text;
    }

    /* 這一部作品上次看到哪裡. 片庫裡沒有的也算 —— home.js 的名稱表認得出它是誰 */
    function lastWatched(item) {
        return AGP.lastWatchedFor ? AGP.lastWatchedFor(item.title) : null;
    }

    /* 「看到第 3 集」+ 進度條 + 一顆接著播的按鈕.
       這是「所有動畫 → 點進一部作品」之後最想知道的東西: 這部我上次看到哪,
       按下去要從哪裡接. 以前這張 sheet 完全沒有這個資訊, 只能自己回想. */
    function continueHtml(detail) {
        var last = lastWatched(detail);
        if (!last || last.ended || !last.progress || last.progress.done) { return ''; }

        var ratio = last.progress.ratio;
        var label = episodeLabel(last.episode);
        var remaining = (last.progress.remaining !== null && last.progress.remaining !== undefined)
            ? '剩餘 ' + Math.max(1, Math.round(last.progress.remaining / 60)) + ' 分'
            : '已看到 ' + AGP.formatClock(last.progress.seconds);

        /* 這一集在片庫裡就是一條連結; 沒有的話跟下面那顆「邊看邊下載」走同一條
           路 —— 先排一個 single 任務再進播放器, 不然只會拿到一個 404 */
        var episode = episodeBySn(detail, last.sn);
        var playable = !!(episode && episode.local);
        /* 插件來源沒有邊看邊下載 —— 那條路是動畫瘋的 HLS 下載. 不在片庫就不給按鈕 */
        if (!playable && detail.provider) { return ''; }
        var action = playable
            ? '<a class="agp-btn agp-continue-play" href="./watch?id=' +
                AGP.escapeHtml(encodeURIComponent(last.sn)) + '">' +
                AGP.icon('play', 16) + ' 繼續觀看 ' + AGP.escapeHtml(label) + '</a>'
            : '<button class="agp-btn agp-continue-play" type="button" data-stream="' +
                AGP.escapeHtml(last.sn) + '">' +
                AGP.icon('play', 16) + ' 繼續觀看 ' + AGP.escapeHtml(label) + '</button>';

        return '<div class="agp-continue-card">' +
            '<div class="agp-continue-head">' + AGP.icon('play', 15) +
            '<strong>看到 ' + AGP.escapeHtml(label) + '</strong>' +
            '<em>' + AGP.escapeHtml(remaining) + '</em></div>' +
            (ratio !== null && ratio !== undefined
                ? '<span class="agp-continue-bar"><i style="width:' +
                    (ratio * 100).toFixed(1) + '%"></i></span>'
                : '') +
            action + '</div>';
    }

    /* 動畫瘋以外的作品標出來源: 同一部作品兩邊都有的時候, 光看標題分不出
       點進去是哪一邊的集數表 */
    function sourceBadge(item) {
        return item.providerName
            ? '<span class="agp-poster-source">' + AGP.escapeHtml(item.providerName) + '</span>'
            : '';
    }

    function catalogPoster(item, rank) {
        var watched = watchedLabel(item);
        return '<a class="agp-poster"' + cardAttrs(item) + '>' +
            '<span class="agp-poster-art">' + coverArt(item) +
            (rank ? '<span class="agp-poster-rank">' + rank + '</span>' : '') +
            sourceBadge(item) +
            '</span>' +
            '<span class="agp-poster-foot"><strong>' + AGP.escapeHtml(item.title) + '</strong>' +
            '<small>' + (watched
                ? '<b class="agp-poster-watched">' + AGP.escapeHtml(watched) + '</b>'
                : AGP.escapeHtml(item.info || item.volume || '') +
                    (item.popular ? ' · ' + AGP.escapeHtml(item.popular) : '')) + '</small>' +
            '</span></a>';
    }

    function posterGrid(items, ranked) {
        return '<div class="agp-poster-grid">' + items.map(function (item, i) {
            return catalogPoster(item, ranked ? i + 1 : 0);
        }).join('') + '</div>';
    }

    /* --- sections ---------------------------------------------------------- */

    function renderSeason() {
        var host = el('homeSeason');
        if (!host) { return; }
        var items = (state.index && state.index.season) || [];
        if (!items.length) {
            host.innerHTML = '';
            return;
        }
        host.innerHTML = AGP.sectionHtml('season', '本季新番',
            AGP.railHtml(items.map(catalogCard).join(''), 'railSeason'));
        host.querySelectorAll('.agp-rail-wrap').forEach(AGP.wireRail);
    }

    function renderSchedule() {
        var host = el('homeSchedule');
        if (!host) { return; }
        var days = (state.index && state.index.schedule) || [];
        if (!days.length) {
            host.innerHTML = '';
            return;
        }

        var tabs = days.map(function (day) {
            return '<button class="agp-daytab' + (day.weekday === state.weekday ? ' is-on' : '') +
                '" type="button" data-weekday="' + day.weekday + '">' +
                AGP.escapeHtml(day.label) + '<em>' + day.episodes.length + '</em></button>';
        }).join('');

        var today = days.filter(function (day) { return day.weekday === state.weekday; })[0] || days[0];
        var rows = today.episodes.map(function (episode) {
            /* Only the rows 本季新番 also lists carry an animeSn, and without
               one there is no detail sheet to open -- so those stay plain text
               rather than becoming a link that goes nowhere. */
            var tag = episode.animeSn ? 'a' : 'div';
            return '<' + tag + ' class="agp-slot"' + (episode.animeSn ? cardAttrs(episode) : '') + '>' +
                '<span class="agp-slot-time">' + AGP.escapeHtml(episode.time) + '</span>' +
                '<span class="agp-slot-art">' + coverArt(episode) + '</span>' +
                '<span class="agp-slot-body">' +
                '<strong>' + AGP.escapeHtml(episode.title) + '</strong>' +
                '<small>' + AGP.escapeHtml(episode.volume) + '</small></span>' +
                '</' + tag + '>';
        }).join('');

        host.innerHTML = AGP.sectionHtml('weekly', '更新時間表',
            '<div class="agp-daytabs">' + tabs + '</div>' +
            (rows ? '<div class="agp-slots">' + rows + '</div>'
                : '<p class="agp-empty">這天沒有排定更新。</p>'));
    }

    function renderHot() {
        var host = el('homeCatalogHot');
        if (!host) { return; }
        var items = (state.index && state.index.hot) || [];
        host.innerHTML = items.length
            ? AGP.sectionHtml('hot', '近期熱播', posterGrid(items, true))
            : '';
    }

    function renderNewAdded() {
        var host = el('homeCatalogNew');
        if (!host) { return; }
        var items = (state.index && state.index.newAdded) || [];
        host.innerHTML = items.length
            ? AGP.sectionHtml('newadded', '最新上架', posterGrid(items, false))
            : '';
    }

    function pagerHtml() {
        if (state.pages < 2) { return ''; }
        return '<div class="agp-pager">' +
            '<button class="agp-btn agp-btn--ghost" type="button" data-page="' + (state.page - 1) +
            '"' + (state.page <= 1 ? ' disabled' : '') + '>' + AGP.icon('chevronLeft', 14) + ' 上一頁</button>' +
            '<span>第 ' + state.page + ' / ' + state.pages + ' 頁</span>' +
            '<button class="agp-btn agp-btn--ghost" type="button" data-page="' + (state.page + 1) +
            '"' + (state.page >= state.pages ? ' disabled' : '') + '>下一頁 ' +
            AGP.icon('chevronRight', 14) + '</button>' +
            '</div>';
    }

    function renderCatalog(payload) {
        var host = el('homeCatalog');
        if (!host) { return; }
        var query = state.query.trim();
        var body;

        if (!payload) {
            /* 每敲一個字就把整片格子換成骨架, 頁面高度跟著一縮一放, 底下的東西
               就在腳下彈上彈下. 畫面上已經有東西的話, 讓它留著等新的接手 */
            if (host.dataset.filled === '1') {
                host.classList.add('is-loading');
                return;
            }
            body = '<div class="agp-poster-grid">' +
                new Array(15).join('<div class="agp-skeleton agp-poster-skeleton"></div>') + '</div>';
        } else if (payload.loading && !payload.items.length) {
            body = '<p class="agp-empty" role="status">正在準備動畫片單，完成後會自動顯示…</p>';
        } else if (payload.error || (payload.retryAfter && !payload.items.length)) {
            body = '<p class="agp-empty" role="status">片單暫時無法載入，稍後會自動重試。</p>';
        } else if (!payload.items.length) {
            body = '<p class="agp-empty">' + (query || state.tag
                ? '找不到符合篩選條件的作品。'
                : state.provider === 'all' || state.provider === 'bahamut'
                    ? '目前拿不到動畫瘋的片單。' : '目前拿不到這個來源的片單。') + '</p>';
        } else {
            body = '<p class="agp-count">' + (query ? '找到 ' : '共 ') + state.total + ' 部作品</p>' +
                posterGrid(payload.items, false) + pagerHtml();
        }

        host.classList.remove('is-loading');
        host.innerHTML = AGP.sectionHtml('all', query || state.tag ? '搜尋結果' : '所有動畫', body);
        if (payload) { host.dataset.filled = '1'; }
    }

    /* --- catalogue data ---------------------------------------------------- */

    var catalogToken = 0;
    var catalogRetryTimer = 0;
    var catalogController = null;
    var catalogDisabled = false;
    var detailRetryTimer = 0;

    async function loadCatalog() {
        if (catalogDisabled) { return; }
        global.clearTimeout(catalogRetryTimer);
        if (catalogController) { catalogController.abort(); }
        catalogController = new AbortController();
        /* Every keystroke starts a request and they do not come back in order;
           a slow page 1 landing after a fast page 2 would silently replace the
           grid the reader is looking at. */
        var token = ++catalogToken;
        renderCatalog(null);
        var url = './catalog/all.json?page=' + state.page +
            (state.query.trim() ? '&q=' + encodeURIComponent(state.query.trim()) : '') +
            (state.tag ? '&tag=' + encodeURIComponent(state.tag) : '') +
            '&sort=' + encodeURIComponent(state.sort) +
            '&provider=' + encodeURIComponent(state.provider);
        var payload;
        try {
            var response = await fetch(url, { signal: catalogController.signal });
            if (!response.ok) { throw response.status; }
            payload = await response.json();
        } catch (error) {
            if (error && error.name === 'AbortError') { return; }
            payload = { items: [], page: 1, pages: 1, total: 0,
                error: true, retryAfter: error === 403 || error === 404 ? 0 : 60 };
        }
        if (token !== catalogToken) { return; }
        state.page = payload.page || 1;
        state.pages = payload.pages || 1;
        state.total = payload.total || 0;
        state.lastPayload = payload;
        renderCatalog(payload);
        if (payload.loading || payload.retryAfter) {
            catalogRetryTimer = global.setTimeout(loadCatalog,
                Math.max(2, Number(payload.retryAfter) || 2) * 1000);
        }
    }

    /* --- detail sheet ------------------------------------------------------ */

    function sheetHost() {
        var host = el('catalogSheet');
        if (host) { return host; }
        host = document.createElement('div');
        host.id = 'catalogSheet';
        host.className = 'agp-sheet';
        host.hidden = true;
        host.innerHTML = '<div class="agp-sheet-backdrop" data-sheet-close="1"></div>' +
            '<div class="agp-sheet-panel" role="dialog" aria-modal="true" aria-label="作品資訊">' +
            '<button class="agp-sheet-x" type="button" data-sheet-close="1" aria-label="關閉">' +
            AGP.icon('x', 18) + '</button>' +
            '<div class="agp-sheet-body" id="catalogSheetBody"></div></div>';
        document.body.appendChild(host);
        return host;
    }

    function chip(iconName, text) {
        if (!text) { return ''; }
        return '<span class="agp-chip">' + (iconName ? AGP.icon(iconName, 13) : '') +
            AGP.escapeHtml(String(text)) + '</span>';
    }

    function firstLocalEpisode(detail) {
        var groups = detail.groups || [];
        for (var g = 0; g < groups.length; g++) {
            var episodes = groups[g].episodes;
            for (var e = 0; e < episodes.length; e++) {
                if (episodes[e].local) { return episodes[e]; }
            }
        }
        return null;
    }

    function episodeBySn(detail, videoSn) {
        var groups = detail.groups || [];
        for (var g = 0; g < groups.length; g++) {
            var episodes = groups[g].episodes;
            for (var e = 0; e < episodes.length; e++) {
                if (String(episodes[e].videoSn) === String(videoSn)) { return episodes[e]; }
            }
        }
        return null;
    }

    /* 插件來源的集數沒有動畫瘋的 videoSn —— 還沒下載的那幾集在片庫裡根本
       還沒有編號. 排下載用的是來源自己的集數編號 */
    function providerQueueKey(detail, episodeId) {
        return (detail.animeSn || '') + '#' + episodeId;
    }

    /* 插件來源宣告了自己能做什麼 (plugin_system.CATALOG_FEATURES). 伺服器一律
       補齊每一個鍵, 沒有 features 的是舊伺服器 —— 那時候插件來源都能下載 */
    function can(detail, feature) {
        var features = detail && detail.features;
        return features ? !!features[feature] : feature !== 'tags';
    }

    function providerEpisodeHtml(episode, here, mark) {
        var label = episode.episode || '?';
        if (state.queued[providerQueueKey(state.detail, episode.episodeId)]) {
            return '<span class="agp-ep is-queued' + (here ? ' is-here' : '') + '" title="已加入下載">' +
                AGP.icon('clock', 12) + AGP.escapeHtml(label) + mark + '</span>';
        }
        /* 這個來源不能單集下載, 或者這個帳號不能下載: 格子只是一個集數, 按了沒用
           的按鈕比沒有按鈕更糟 */
        if (!can(state.detail, 'download') || !canDownload()) {
            return '<span class="agp-ep' + (here ? ' is-here' : '') + '">' +
                AGP.escapeHtml(label) + mark + '</span>';
        }
        return '<button class="agp-ep' + (here ? ' is-here' : '') + '" type="button" data-provider-episode="' +
            AGP.escapeHtml(episode.episodeId) + '" title="下載這一集">' +
            AGP.escapeHtml(label) + mark + '</button>';
    }

    function episodeHtml(episode) {
        var label = episode.episode || '?';
        /* 上次看到的那一格標出來 —— 不必在一百多格裡自己找 */
        var here = state.resumeSn && String(state.resumeSn) === String(episode.videoSn);
        var mark = here ? AGP.icon('play', 11) : '';
        if (episode.local) {
            return '<a class="agp-ep is-local' + (here ? ' is-here' : '') + '" href="./watch?id=' +
                AGP.escapeHtml(encodeURIComponent(episode.videoSn)) + '">' +
                AGP.icon('check', 12) + AGP.escapeHtml(label) + mark + '</a>';
        }
        if (episode.episodeId) { return providerEpisodeHtml(episode, here, mark); }
        var queued = state.queued[episode.videoSn];
        if (queued) {
            /* 排進去的那一刻就能看了, 沒有理由讓它繼續是一個按不動的灰格子.
               streaming=1 是給 /watch 的憑據 —— 任務剛送出去、進度紀錄還沒建立的
               那幾秒, 有它播放頁才會擺出播放器等分片, 而不是回一句找不到 */
            return '<a class="agp-ep is-queued' + (here ? ' is-here' : '') + '" title="邊看邊下載" href="./watch?id=' +
                AGP.escapeHtml(encodeURIComponent(episode.videoSn)) + '&streaming=1">' +
                AGP.icon('play', 12) + AGP.escapeHtml(label) + mark + '</a>';
        }
        return '<button class="agp-ep' + (here ? ' is-here' : '') + '" type="button" data-episode="' +
            AGP.escapeHtml(episode.videoSn) + '">' + AGP.escapeHtml(label) + mark + '</button>';
    }

    function groupHtml(group, index) {
        var episodes = group.episodes;
        var shown = state.expanded[index] ? episodes : episodes.slice(0, EPISODES_SHOWN);
        var more = episodes.length - shown.length;
        return '<div class="agp-epgroup">' +
            '<h4>' + AGP.escapeHtml(group.name) + '<em>' + episodes.length + ' 集</em></h4>' +
            '<div class="agp-eps">' + shown.map(episodeHtml).join('') + '</div>' +
            (more > 0 ? '<button class="agp-btn agp-btn--ghost agp-epmore" type="button" data-group="' +
                index + '">顯示其餘 ' + more + ' 集</button>' : '') +
            '</div>';
    }

    /* 插件來源: 立即觀看 (片庫有的話)、整部加入下載、回原站. 沒有邊看邊下載,
       也沒有畫質可挑 —— 站上每一集只有一種檔案 */
    function providerActionsHtml(detail) {
        var local = firstLocalEpisode(detail);
        var buttons = [];
        if (local) {
            buttons.push('<a class="agp-btn" href="./watch?id=' +
                AGP.escapeHtml(encodeURIComponent(local.videoSn)) + '">' +
                AGP.icon('play', 16) + ' 立即觀看</a>');
        }
        var subscribe = can(detail, 'subscribe');
        var single = can(detail, 'download');
        if (canDownload() && subscribe) {
            buttons.push('<button class="agp-btn' + (local ? ' agp-btn--ghost' : '') +
                '" type="button" data-download="all">' +
                AGP.icon('plusSquare', 16) + ' 加入下載</button>');
        }
        if (detail.sourceUrl) {
            buttons.push('<a class="agp-btn agp-btn--ghost" target="_blank" rel="noopener noreferrer" href="' +
                AGP.escapeHtml(detail.sourceUrl) + '">' + AGP.icon('share', 15) + ' 在 ' +
                AGP.escapeHtml(detail.providerName || '原站') + ' 開啟</a>');
        }
        var hint;
        if (!subscribe && !single) {
            hint = '這個來源只能瀏覽，不能從這裡下載。';
        } else if (!canDownload()) {
            hint = '請聯絡站台管理員加入下載。';
        } else if (subscribe && single) {
            hint = '「加入下載」會下載全部集數並追蹤之後的更新，點下面的集數則只下載那一集。';
        } else if (subscribe) {
            hint = '「加入下載」會下載全部集數並追蹤之後的更新。';
        } else {
            hint = '點下面的集數下載那一集。';
        }
        return '<div class="agp-sheet-actions">' + buttons.join('') + '</div>' +
            (local ? '' : '<p class="agp-sheet-hint">這部作品還沒有下載到片庫，' + hint + '</p>');
    }

    function actionsHtml(detail) {
        if (detail.provider) { return providerActionsHtml(detail); }
        var local = firstLocalEpisode(detail);
        /* 「這一集下載過了嗎」跟「這部下載過了嗎」是兩件事. 按下去播的是
           detail.videoSn 那一集, 所以要問的也是那一集 -- 不然看完第 41 集,
           第 42 集的邊看邊下載就跟著消失了 */
        var current = episodeBySn(detail, detail.videoSn);
        var buttons = [];

        if (local) {
            buttons.push('<a class="agp-btn" href="./watch?id=' +
                AGP.escapeHtml(encodeURIComponent(local.videoSn)) + '">' +
                AGP.icon('play', 16) + ' 立即觀看</a>');
        }
        if (canDownload()) {
            /* 邊看邊下載: 下載一開始, temp 裡就是一份 HLS 串流, 播放器直接吃那個.
               對動畫瘋來說跟單純按下載完全一樣, 不會多開一條連線去搶頻寬 */
            if (!(current && current.local)) {
                buttons.push('<button class="agp-btn" type="button" data-stream="' +
                    AGP.escapeHtml(detail.videoSn) + '">' +
                    AGP.icon('play', 16) + ' 邊看邊下載</button>');
            }
            buttons.push('<button class="agp-btn agp-btn--ghost" type="button" data-download="all">' +
                AGP.icon('plusSquare', 16) + ' 加入下載</button>');
            buttons.push('<select class="agp-select" id="catalogResolution" aria-label="下載畫質">' +
                RESOLUTIONS.map(function (value) {
                    return '<option value="' + value + '">' + value + 'P</option>';
                }).join('') + '</select>');
        }
        buttons.push('<a class="agp-btn agp-btn--ghost" target="_blank" rel="noopener"' +
            ' href="https://ani.gamer.com.tw/animeVideo.php?sn=' +
            AGP.escapeHtml(encodeURIComponent(detail.videoSn)) + '">' +
            AGP.icon('share', 15) + ' 在動畫瘋開啟</a>');

        return '<div class="agp-sheet-actions">' + buttons.join('') + '</div>' +
            (local ? '' : '<p class="agp-sheet-hint">這部作品還沒有下載到片庫，' +
                (canDownload() ? '「邊看邊下載」會立刻開始播放，檔案在背景繼續下載。'
                    : '請聯絡站台管理員加入下載。') + '</p>');
    }

    function renderSheet() {
        var body = el('catalogSheetBody');
        if (!body) { return; }
        var detail = state.detail;

        if (!detail) {
            body.innerHTML = '<div class="agp-sheet-loading">' + AGP.icon('loader', 22) + ' 載入中…</div>';
            return;
        }
        if (detail.error) {
            body.innerHTML = '<div class="agp-sheet-loading">' + AGP.escapeHtml(detail.error) + '</div>';
            return;
        }

        var meta = chip('', detail.providerName) +
            chip('star', detail.score || '') + chip('eye', detail.popular) +
            chip('clock', detail.seasonStart) +
            chip('', detail.totalEpisode ? '共 ' + detail.totalEpisode + ' 集' : '') +
            chip('', detail.publisher) + chip('', detail.director);

        body.innerHTML =
            '<div class="agp-sheet-hero">' +
            '<span class="agp-sheet-cover">' + coverArt(detail) + '</span>' +
            '<div class="agp-sheet-head">' +
            '<h3>' + AGP.escapeHtml(detail.title) + '</h3>' +
            '<div class="agp-chips">' + meta + '</div>' +
            ((detail.tags || []).length ? '<div class="agp-chips agp-chips--tag">' +
                detail.tags.map(function (tag) { return chip('', tag); }).join('') + '</div>' : '') +
            actionsHtml(detail) +
            '</div></div>' +
            continueHtml(detail) +
            synopsisHtml(detail.content) +
            (detail.groups || []).map(groupHtml).join('');
    }

    function synopsisHtml(content) {
        if (!content) { return ''; }
        if (content.length <= SYNOPSIS_CLAMP || state.synopsis) {
            return '<p class="agp-sheet-text">' + AGP.escapeHtml(content) + '</p>';
        }
        return '<div class="agp-synopsis">' +
            '<p class="agp-sheet-text is-clamped">' + AGP.escapeHtml(content) + '</p>' +
            '<button class="agp-synopsis-more" type="button" data-synopsis="1">展開 ' +
            AGP.icon('chevronDown', 13) + '</button></div>';
    }

    /* 動畫瘋的作品編號是純數字, 插件來源是「來源:編號」. 其他的都不是編號 —— 舊版
       首頁「繼續觀看」認不出作品編號的時候, 是拿片名湊出 #anime-<片名> 的 */
    function isAnimeSn(value) {
        /* 跟 Server.py 的 _PROVIDER_ID / _PROVIDER_ITEM_ID 同一套規則. 片名也可能
           長得像「Re:從零開始」, 所以不能光看有沒有冒號 */
        return /^[0-9]+$/.test(value) || /^[a-z0-9_-]{1,32}:[A-Za-z0-9_-]{1,64}$/.test(value);
    }

    function sameTitle(a, b) {
        return String(a || '').trim().toLowerCase() === String(b || '').trim().toLowerCase();
    }

    /* home.js 的「繼續觀看」要連到作品資訊, 片名 -> 作品編號先在手上這幾區找 */
    AGP.catalogItemFor = function (title) {
        if (!String(title || '').trim() || !state.index) { return null; }
        var pools = [state.index.season || [], state.index.hot || [], state.index.newAdded || []];
        for (var p = 0; p < pools.length; p++) {
            for (var i = 0; i < pools[p].length; i++) {
                if (pools[p][i].animeSn && sameTitle(pools[p][i].title, title)) { return pools[p][i]; }
            }
        }
        return null;
    };

    /* 看過的那一集 -> 它是哪一部作品. /watch/series.json 認得線上看過的集數,
       順手把整部的名稱表 (連同作品編號) 存起來, 下一次首頁就直接連對了 */
    async function animeSnForVideo(videoSn) {
        if (!videoSn) { return ''; }
        try {
            var series = await getJson('./watch/series.json?id=' + encodeURIComponent(videoSn));
            AGP.rememberNames(AGP.namesFromSeries(series));
            return series && series.animeSn ? String(series.animeSn) : '';
        } catch (error) {
            return '';
        }
    }

    /* 片名 -> 片單裡同名的那一部. 書籤、舊連結、或是那一集的集數表已經過期的時候
       就只剩這條路 */
    async function animeSnForTitle(title) {
        if (!String(title || '').trim()) { return ''; }
        try {
            var data = await getJson('./catalog/all.json?q=' + encodeURIComponent(title.trim()));
            var items = data.items || [];
            var hit = items.filter(function (item) { return sameTitle(item.title, title); })[0] ||
                (items.length === 1 ? items[0] : null);
            return hit ? String(hit.animeSn) : '';
        } catch (error) {
            return '';
        }
    }

    /* #anime- 後面接的是片名: 先問它是哪一部, 再把網址換成真正的作品編號 ——
       換的是同一筆歷史紀錄, 上一頁還是回到原本的地方 */
    async function resolveSheet(ref) {
        var hint = state.videoHint;
        state.videoHint = '';
        var animeSn = await animeSnForVideo(hint) || await animeSnForTitle(ref);
        if (state.sheetSn !== ref) { return; }
        if (!animeSn) {
            state.detail = { error: '拿不到這部作品的資訊。' };
            renderSheet();
            return;
        }
        try {
            global.history.replaceState(global.history.state, '',
                global.location.pathname + global.location.search + HASH_PREFIX + animeSn);
        } catch (error) { /* 網址沒換到只是不好看, sheet 照樣打開 */ }
        state.sheetSn = animeSn;
        state.detail = state.details[animeSn] || null;
        state.resumeSn = resumeSnOf(state.detail);
        loadDetail(animeSn);
    }

    async function loadDetail(animeSn) {
        if (!isAnimeSn(animeSn)) {
            state.detail = null;
            renderSheet();
            resolveSheet(animeSn);
            return;
        }
        if (state.details[animeSn]) {
            state.detail = state.details[animeSn];
            state.resumeSn = resumeSnOf(state.detail);
            renderSheet();
            return;
        }
        state.detail = null;
        renderSheet();
        var detail;
        try {
            detail = await getJson('./catalog/anime.json?sn=' + encodeURIComponent(animeSn));
        } catch (status) {
            detail = { error: status === 403 ? '請先登入再瀏覽作品資訊。' : '拿不到這部作品的資訊。' };
        }
        /* The reader may have closed the sheet, or opened another title, while
           this was in flight. */
        if (state.sheetSn !== animeSn) { return; }
        if (detail.loading) {
            global.clearTimeout(detailRetryTimer);
            detailRetryTimer = global.setTimeout(function () {
                if (state.sheetSn === animeSn) { loadDetail(animeSn); }
            }, Math.max(2, Number(detail.retryAfter) || 2) * 1000);
            return;
        }
        state.details[animeSn] = detail;
        state.detail = detail;
        state.resumeSn = resumeSnOf(detail);
        /* 這一部作品的名字留一份給下一頁 —— 作品資訊本身就是一份集數表 */
        AGP.rememberNames(AGP.namesFromSeries(detail));
        renderSheet();
    }

    /* 這一部作品上次看到哪一集. 片庫裡沒有的也算 —— home.js 的名稱表認得出它 */
    function resumeSnOf(detail) {
        if (!detail || !detail.title) { return ''; }
        var last = lastWatched(detail);
        if (!last || last.ended || !last.progress || last.progress.done) { return ''; }
        return last.sn;
    }

    function openSheet(animeSn) {
        global.clearTimeout(detailRetryTimer);
        var host = sheetHost();
        state.sheetSn = animeSn;
        state.expanded = {};
        state.synopsis = false;
        state.detail = state.details[animeSn] || null;
        state.resumeSn = resumeSnOf(state.detail);
        host.hidden = false;
        document.body.classList.add('agp-sheet-open');
        renderSheet();
        loadDetail(animeSn);
    }

    function closeSheet() {
        global.clearTimeout(detailRetryTimer);
        var host = el('catalogSheet');
        state.sheetSn = '';
        state.detail = null;
        state.videoHint = '';
        if (host) { host.hidden = true; }
        document.body.classList.remove('agp-sheet-open');
    }

    /* location.hash 讀回來是編碼過的; 片名 (舊連結) 要解回原字才比對得上 */
    function snFromHash() {
        var hash = global.location.hash || '';
        if (hash.indexOf(HASH_PREFIX) !== 0) { return ''; }
        var raw = hash.slice(HASH_PREFIX.length);
        try {
            return decodeURIComponent(raw);
        } catch (error) {
            return raw;
        }
    }

    /* The hash is the single source of truth for what is open, so Back, the
       iOS swipe-back gesture and a pasted link all land in the same place. */
    function syncSheetToHash() {
        var sn = snFromHash();
        if (sn === state.sheetSn) { return; }
        if (sn) {
            openSheet(sn);
        } else {
            closeSheet();
        }
    }

    /* Back is the right way out of a sheet this page pushed. Arriving on a
       shared #anime- link pushed nothing, though, and going back from there
       leaves the site -- so that case rewrites the URL in place. */
    function dismissSheet() {
        if (state.pushed) {
            state.pushed = false;
            global.history.back();
            return;
        }
        try {
            global.history.replaceState(global.history.state, '',
                global.location.pathname + global.location.search);
        } catch (error) {
            /* An unchanged hash is a cosmetic problem; a stuck sheet is not. */
        }
        closeSheet();
    }

    /* --- downloads --------------------------------------------------------- */

    var toast = AGP.toast;

    async function addSeriesToSnList(videoSn) {
        try {
            var response = await fetch('./sn_list/add', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json;charset=utf-8' },
                body: JSON.stringify({ sn: videoSn, mode: 'all' })
            });
            if (!response.ok) { throw response.status; }
        } catch (status) {
            toast(status === 401 || status === 403
                ? '需要管理員權限才能更新 sn_list。' : '加入 sn_list 失敗。');
            return false;
        }
        toast('已加入 sn_list，會依最大併發數排程下載。');
        return true;
    }

    async function queueDownload(videoSn, mode) {
        if (mode === 'all') {
            return addSeriesToSnList(videoSn);
        }
        var picker = el('catalogResolution');
        var payload = {
            sn: videoSn,
            resolution: picker ? picker.value : '1080',
            mode: mode,
            thread: 1,
            classify: true,
            danmu: true
        };
        try {
            var response = await fetch('./manualTask', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json;charset=utf-8' },
                body: JSON.stringify(payload)
            });
            if (!response.ok) { throw response.status; }
        } catch (status) {
            toast(status === 401 || status === 403 ? '需要管理員權限才能下載。' : '加入下載失敗。');
            return false;
        }
        state.queued[videoSn] = true;
        toast('已加入下載佇列。');
        renderSheet();
        return true;
    }

    /* 插件來源的下載. 伺服器轉給插件去排 —— 單集就是那幾集, all 是整部追番 */
    async function queueProviderDownload(detail, episodeIds, mode) {
        var body = {};
        try {
            var response = await fetch('./catalog/download', {
                method: 'POST',
                headers: { 'Content-Type': 'application/json;charset=utf-8' },
                body: JSON.stringify({ sn: detail.animeSn, mode: mode, episodes: episodeIds })
            });
            body = await response.json().catch(function () { return {}; });
            if (!response.ok) { throw response.status; }
        } catch (status) {
            toast(status === 401 || status === 403 ? '需要管理員權限才能下載。'
                : (body && body.message) || '加入下載失敗。');
            return false;
        }
        (detail.groups || []).forEach(function (group) {
            group.episodes.forEach(function (episode) {
                if (!episode.local && (mode === 'all' || episodeIds.indexOf(episode.episodeId) >= 0)) {
                    state.queued[providerQueueKey(detail, episode.episodeId)] = true;
                }
            });
        });
        toast(body.message || '已加入下載佇列。');
        if (state.detail === detail) { renderSheet(); }
        return true;
    }

    /* 排下載, 然後就走. 失敗的話 queueDownload 已經吐過 toast 說明原因了, 這裡再
       跳過去只會讓人對著一個永遠不會開始的播放器等 */
    async function startStreaming(videoSn) {
        if (!state.queued[videoSn] && !await queueDownload(videoSn, 'single')) { return; }
        global.location.href = './watch?id=' + encodeURIComponent(videoSn) + '&streaming=1';
    }

    /* --- wiring ------------------------------------------------------------ */

    function onClick(event) {
        if (event.defaultPrevented) { return; }

        if (event.target.closest('[data-sheet-close]')) {
            event.preventDefault();
            dismissSheet();
            return;
        }

        var card = event.target.closest('[data-anime-sn]');
        /* Modified clicks stay with the browser: they are how somebody opens a
           title in a second tab, and the href is a real URL. */
        if (card && !event.metaKey && !event.ctrlKey && !event.shiftKey && event.button === 0) {
            event.preventDefault();
            var sn = card.dataset.animeSn;
            if (sn === state.sheetSn) { return; }
            /* 首頁「繼續觀看」認不出作品編號的那一格帶著看過的那一集, 拿它去問
               比拿片名去猜準 */
            state.videoHint = card.dataset.videoSn || '';
            global.history.pushState({ agpSheet: sn }, '',
                global.location.pathname + global.location.search + HASH_PREFIX +
                (isAnimeSn(sn) ? sn : encodeURIComponent(sn)));
            state.pushed = true;
            openSheet(sn);
            return;
        }

        var day = event.target.closest('[data-weekday]');
        if (day) {
            state.weekday = Number(day.dataset.weekday);
            renderSchedule();
            return;
        }

        var page = event.target.closest('[data-page]');
        if (page && !page.disabled) {
            state.page = Number(page.dataset.page);
            loadCatalog();
            var host = el('homeCatalog');
            if (host) { host.scrollIntoView({ behavior: 'smooth', block: 'start' }); }
            return;
        }

        if (event.target.closest('[data-synopsis]')) {
            state.synopsis = true;
            renderSheet();
            return;
        }

        var group = event.target.closest('[data-group]');
        if (group) {
            state.expanded[group.dataset.group] = true;
            renderSheet();
            return;
        }

        var stream = event.target.closest('[data-stream]');
        if (stream) {
            startStreaming(stream.dataset.stream);
            return;
        }

        var episode = event.target.closest('[data-episode]');
        if (episode && !episode.disabled) {
            queueDownload(episode.dataset.episode, 'single');
            return;
        }

        var providerEpisode = event.target.closest('[data-provider-episode]');
        if (providerEpisode && state.detail && state.detail.provider) {
            queueProviderDownload(state.detail, [providerEpisode.dataset.providerEpisode], 'single');
            return;
        }

        var download = event.target.closest('[data-download]');
        if (download && state.detail && state.detail.provider) {
            queueProviderDownload(state.detail, [], 'all');
            return;
        }
        if (download && state.detail && state.detail.videoSn) {
            queueDownload(state.detail.videoSn, download.dataset.download);
        }
    }

    function wireSearch() {
        var input = el('homeSearch');
        if (!input) { return; }
        var timer = 0;
        input.addEventListener('input', function () {
            global.clearTimeout(timer);
            timer = global.setTimeout(function () {
                state.query = input.value;
                state.page = 1;
                loadCatalog();
            }, SEARCH_DEBOUNCE);
        });
    }

    function wireFilters() {
        var tag = el('catalogTag');
        var sort = el('catalogSort');
        var provider = el('catalogProvider');
        if (!tag || !sort) { return; }
        if (provider) {
            provider.addEventListener('change', function () {
                state.provider = provider.value;
                /* 標籤是動畫瘋的分類, 插件來源有宣告 tags 才用得上. 只看一個沒有
                   標籤的來源時就別讓人選一個一定是零筆的篩選 */
                var chosen = state.providers.filter(function (item) {
                    return item.id === state.provider;
                })[0];
                var tagged = state.provider === 'all' || can(chosen, 'tags');
                tag.disabled = !tagged;
                if (!tagged && state.tag) {
                    state.tag = '';
                    tag.value = '';
                }
                state.page = 1;
                loadCatalog();
            });
        }
        tag.addEventListener('change', function () {
            state.tag = tag.value;
            state.page = 1;
            loadCatalog();
        });
        sort.addEventListener('change', function () {
            state.sort = sort.value;
            state.page = 1;
            loadCatalog();
        });
    }

    async function loadTags() {
        try {
            var payload = await getJson('./catalog/tags.json');
            if (catalogDisabled || !Array.isArray(payload.tags)) { return; }
            var tag = el('catalogTag');
            payload.tags.forEach(function (name) {
                var option = document.createElement('option');
                option.value = String(name);
                option.textContent = String(name);
                tag.appendChild(option);
            });
        } catch (error) { /* catalogue still works without the tag list */ }
    }

    /* 只有動畫瘋一個來源的話 (沒開 anime1.me 之類的插件), 來源篩選整個不出現 */
    async function loadProviders() {
        var select = el('catalogProvider');
        if (!select) { return; }
        try {
            var payload = await getJson('./catalog/providers.json');
            if (catalogDisabled || !Array.isArray(payload.providers) || payload.providers.length < 2) {
                return;
            }
            state.providers = payload.providers;
            payload.providers.forEach(function (provider) {
                var option = document.createElement('option');
                option.value = String(provider.id);
                option.textContent = String(provider.name);
                select.appendChild(option);
            });
            select.value = state.provider;
            select.hidden = false;
            var label = document.querySelector('label[for="catalogProvider"]');
            if (label) { label.hidden = false; }
        } catch (error) { /* 拿不到就只是少一個篩選, 片單照樣是全部來源 */ }
    }

    /* Nothing here can run without the routes, which exist only when
       dashboard.online_watch is on. Leaving the hosts empty rather than filling
       them with apologies is what keeps the page from looking half-loaded. */
    function hideCatalog() {
        catalogDisabled = true;
        /* 不然觀看進度一到 (agp:watched), 又會拿失敗的那一包把「片單暫時無法
           載入」畫回剛清空的格子裡 */
        state.lastPayload = null;
        state.index = null;
        ++catalogToken;
        global.clearTimeout(catalogRetryTimer);
        if (catalogController) { catalogController.abort(); }
        global.clearTimeout(detailRetryTimer);
        ['homeSeason', 'homeSchedule', 'homeCatalogHot', 'homeCatalogNew', 'homeCatalog']
            .forEach(function (id) {
                var host = el(id);
                if (host) { host.innerHTML = ''; }
            });
        /* 「這台沒有片單」是整頁的狀態, 不是某一塊的狀態 —— 首頁那一半是空的,
           「所有動畫」那一頁就只剩片庫 */
        document.body.classList.add('agp-no-catalog');
    }

    async function boot() {
        if (!el('homeCatalog')) { return; }

        /* 巴哈 numbers the week 1..7 from Monday; JavaScript numbers it 0..6
           from Sunday. */
        var jsDay = new Date().getDay();
        state.weekday = jsDay === 0 ? 7 : jsDay;

        /* The watch page's search box is a GET form aimed at this page, so a
           search can arrive in the URL rather than through the input. */
        try {
            state.query = new URLSearchParams(global.location.search).get('q') || '';
        } catch (error) {
            state.query = '';
        }

        // These are independent: a slow index must not delay search or a shared
        // detail link, and a cold full-catalogue crawl must not delay the index.
        loadCatalog();
        loadTags();
        loadProviders();
        syncSheetToHash();
        try {
            state.index = await getJson('./catalog/index.json');
        } catch (error) {
            if (error === 403 || error === 404) { hideCatalog(); }
            return;
        }

        renderSeason();
        renderSchedule();
        renderHot();
        renderNewAdded();
    }

    document.addEventListener('click', onClick);
    /* 觀看進度比片單晚到 (或反過來), 到了就把看過的標上去 */
    document.addEventListener('agp:watched', function () {
        if (catalogDisabled) { return; }
        if (state.lastPayload) { renderCatalog(state.lastPayload); }
        if (state.index) {
            renderHot();
            renderNewAdded();
        }
        /* 開著的那一張 sheet 也要跟上: 「看到第幾集」那一格是進度回來才畫得
           出來的, 而 sheet 常常比 /watch/time 早開 */
        if (state.detail) {
            state.resumeSn = resumeSnOf(state.detail);
            renderSheet();
        }
    });
    global.addEventListener('popstate', syncSheetToHash);
    document.addEventListener('keydown', function (event) {
        if (event.key === 'Escape' && state.sheetSn) { dismissSheet(); }
    });

    document.addEventListener('DOMContentLoaded', function () {
        wireSearch();
        wireFilters();
        boot();
    });
}(window));
