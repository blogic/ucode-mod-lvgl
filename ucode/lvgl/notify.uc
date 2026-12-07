'use strict';

import * as lv from 'lv';
import * as uloop from 'uloop';
import { C_RAISED, C_TXT, C_TXT_DIM, C_ACTION, C_WARN, C_ALERT, W,
	 GROUP_RADIUS } from 'lvgl.theme';
import { FONT_SEMI_15, FONT_REG_13, IMAGE_INFO, IMAGE_WARNING, IMAGE_ERROR,
	 IMAGE_CHECK, IMAGE_SHIELD, IMAGE_WIFI, IMAGE_GLOBE, IMAGE_LOCK,
	 IMAGE_SUN } from 'lvgl.assets';
import { label_new, box_new, icon_new } from 'lvgl.widget';

/*
 * A notice is one banner across the top of the glass, on the top layer, so it
 * stays in front of whatever is loaded underneath: a root, a sub page, the
 * idle screen or the keypad. There is one slot and no queue. A notice replaces
 * the one before it, which is what a caller reporting progress wants: first
 * "working", then the outcome, without the first lingering behind the second.
 */

const NOTE_X	= 8;
const NOTE_Y	= 8;
const NOTE_W	= W - 2 * NOTE_X;
const NOTE_PAD	= 10;
const NOTE_GAP	= 3;

const STRIPE_W	= 4;

const ICON	= 17;
const ICON_X	= STRIPE_W + NOTE_PAD;
const TEXT_X	= ICON_X + ICON + NOTE_PAD;
const TEXT_W	= NOTE_W - TEXT_X - NOTE_PAD;

/* Three lines are as much as a glance takes in; the rest is cut with dots. */
const TEXT_LINES = 3;

const LINE_TITLE = lv.font_line_height(FONT_SEMI_15);
const LINE_TEXT	= lv.font_line_height(FONT_REG_13);

const TIMEOUT_DEFAULT = 5;
const TIMEOUT_MAX = 3600;

const LEVELS = {
	info:	C_ACTION,
	warn:	C_WARN,
	error:	C_ALERT
};

/* The marks a caller can name. Anything else is a path to a PNG of its own,
   drawn as a coverage mask like these. */
const ICONS = {
	info:		IMAGE_INFO,
	warning:	IMAGE_WARNING,
	error:		IMAGE_ERROR,
	check:		IMAGE_CHECK,
	shield:		IMAGE_SHIELD,
	wifi:		IMAGE_WIFI,
	globe:		IMAGE_GLOBE,
	lock:		IMAGE_LOCK,
	sun:		IMAGE_SUN
};

const LEVEL_ICONS = {
	info:	'info',
	warn:	'warning',
	error:	'error'
};

/* A busy notice counts dots up behind its last line, one more per step. */
const BUSY_MS	= 400;
const BUSY_DOTS	= 3;

/* What a notice shows while the panel is shut behind its PIN. */
export const LOCKED_SHOW  = 'show';
export const LOCKED_TITLE = 'title';
export const LOCKED_HIDE  = 'hide';

const LOCKED_MODES = [ LOCKED_SHOW, LOCKED_TITLE, LOCKED_HIDE ];

/* Stands in for a missing title while the text is withheld. */
const TITLE_FALLBACK = 'Notification';

let ui, note, timer, busy_timer, watch_fn;
let busy_step = 0;
let shut = false;

function lines_for(text) {
	let lines = 0;

	for (let para in split(text, '\n')) {
		let wide = int((lv.text_width(FONT_REG_13, para) + TEXT_W - 1) /
			       TEXT_W);

		lines += wide > 0 ? wide : 1;
	}

	return lines > TEXT_LINES ? TEXT_LINES : lines;
}

function ui_build() {
	let box = lv.obj(lv.layer_top());

	box.set({ x: NOTE_X, y: NOTE_Y, w: NOTE_W, h: LINE_TITLE });
	box.style({ bg_color: C_RAISED, bg_opa: lv.OPA_COVER,
		    radius: GROUP_RADIUS, clip_corner: true, border_width: 0,
		    pad_all: 0 });
	box.scrollbar(lv.SCROLLBAR_OFF);
	box.scrollable(false);

	/* Taken here, so a tap on the notice never reaches the screen under
	   it and wakes the panel on the way. Dismissed from uloop, outside
	   lv_timer_handler(). */
	box.clickable(true);
	box.on(lv.EVENT_CLICKED, function() {
		timer.set(0);
	});

	let stripe = box_new(box, C_ACTION, 0);
	let icon = icon_new(box, IMAGE_INFO, C_ACTION);
	let title = label_new(box, FONT_SEMI_15, C_TXT, '');
	let text = label_new(box, FONT_REG_13, C_TXT_DIM, '');

	icon.set({ x: ICON_X, y: NOTE_PAD });

	title.set({ x: TEXT_X, y: NOTE_PAD, w: TEXT_W, h: LINE_TITLE });
	title.long_mode(lv.LABEL_LONG_DOTS);

	text.set({ x: TEXT_X, y: NOTE_PAD + LINE_TITLE + NOTE_GAP, w: TEXT_W });
	text.long_mode(lv.LABEL_LONG_DOTS);

	box.hidden(true);

	ui = { box, stripe, icon, title, text };
}

function render() {
	if (!note) {
		ui?.box.hidden(true);

		return;
	}

	let withheld = shut && note.locked != LOCKED_SHOW;

	if (withheld && note.locked == LOCKED_HIDE) {
		ui.box.hidden(true);

		return;
	}

	let title = note.title;
	let text = withheld ? '' : note.text;

	if (title == '') {
		title = withheld ? TITLE_FALLBACK : text;
		text = withheld ? '' : null;
	}

	/* Behind whichever line comes last, a space apart, so it reads as
	   part of the sentence. The space stays while no dot is shown, so the
	   line does not shift. */
	if (note.busy) {
		let dots = ' ' + substr('...', 0, busy_step);

		if (text)
			text += dots;
		else
			title += dots;
	}

	let lines = text ? lines_for(text) : 0;
	let h = NOTE_PAD + LINE_TITLE + NOTE_PAD;

	if (lines)
		h += NOTE_GAP + lines * LINE_TEXT;

	let colour = LEVELS[note.level];

	ui.stripe.set({ x: 0, y: 0, w: STRIPE_W, h });
	ui.stripe.style({ bg_color: colour });
	ui.icon.src(note.image);
	ui.icon.style({ image_recolor: colour });

	ui.title.text(title);
	ui.text.text(text ?? '');
	ui.text.set({ h: lines * LINE_TEXT });
	ui.text.hidden(!lines);

	ui.box.set({ h });
	ui.box.hidden(false);
}

function busy_tick() {
	if (!note?.busy)
		return;

	busy_step = (busy_step + 1) % (BUSY_DOTS + 1);
	render();
	busy_timer.set(BUSY_MS);
}

/**
 * notify_watch - register the handler told when a notice comes and goes
 * @fn: called with true and the notice when one is shown, and with false
 *      when it is dismissed or times out
 */
export function notify_watch(fn) {
	watch_fn = fn;
};

/**
 * notify_view - tell the notice whether the panel is shut behind its PIN
 * @closed: true while the idle screen or the keypad stands in front of the
 *          private pages
 *
 * Called by the page framework on every change of view, so a notice that held
 * its text back shows it once the PIN has been entered.
 */
export function notify_view(closed) {
	closed = !!closed;

	if (closed == shut)
		return;

	shut = closed;
	render();
};

/* Before notify_show(): ucode binds a name where it is read, so a function
   is declared above its first caller. */
/**
 * notify_dismiss - take the notice down
 *
 * Return: false when none was up.
 */
export function notify_dismiss() {
	if (!note)
		return false;

	note = null;
	timer?.set();
	busy_timer?.set();

	render();

	watch_fn?.(false, null);

	return true;
};

/**
 * notify_show - put a notice up, replacing any notice already shown
 * @opts: title and text; level, one of info, warn and error; timeout in
 *        seconds, where 0 keeps the notice until it is tapped or dismissed;
 *        icon, a name from ICONS or the path of a PNG drawn as a coverage
 *        mask, by default the level's own; busy, to count dots up behind the
 *        last line while something is under way; locked, one of show, title
 *        and hide, for what it shows while the panel is shut behind its PIN
 *
 * Call from uloop, never from inside lv_timer_handler().
 *
 * Return: the notice as it was understood, or null with neither a title nor
 * a text.
 */
export function notify_show(opts) {
	let title = trim(`${opts?.title ?? ''}`);
	let text = trim(`${opts?.text ?? ''}`);

	if (title == '' && text == '')
		return null;

	let timeout = int(opts?.timeout ?? TIMEOUT_DEFAULT);

	if (type(timeout) != 'int' || timeout < 0)
		timeout = TIMEOUT_DEFAULT;
	else if (timeout > TIMEOUT_MAX)
		timeout = TIMEOUT_MAX;

	let level = exists(LEVELS, opts?.level) ? opts.level : 'info';
	let icon = LEVEL_ICONS[level];
	let image = ICONS[icon];

	if (exists(ICONS, opts?.icon)) {
		icon = opts.icon;
		image = ICONS[icon];
	}
	else if (type(opts?.icon) == 'string' && substr(opts.icon, 0, 1) == '/') {
		/* lv.image_load() remembers a path it was given before. */
		let own = lv.image_load(opts.icon, true);

		if (own != null) {
			icon = opts.icon;
			image = own;
		}
		else
			warn(sprintf('panel: icon %s could not be loaded\n', opts.icon));
	}

	note = {
		title, text, timeout, level, icon, image,
		busy: !!opts?.busy,
		locked: index(LOCKED_MODES, opts?.locked) >= 0
			? opts.locked : LOCKED_TITLE
	};

	if (!ui)
		ui_build();

	if (!timer)
		timer = uloop.timer(-1, notify_dismiss);

	if (!busy_timer)
		busy_timer = uloop.timer(-1, busy_tick);

	busy_step = 0;

	if (note.busy)
		busy_timer.set(BUSY_MS);
	else
		busy_timer.set();

	if (timeout)
		timer.set(timeout * 1000);
	else
		timer.set();

	render();

	watch_fn?.(true, note);

	let shown = { ...note };

	delete shown.image;

	return shown;
};

/**
 * notify_status - the notice up now
 *
 * Return: the notice and whether it is drawn, or null.
 */
export function notify_status() {
	if (!note)
		return null;

	let shown = { ...note, visible: !(shut && note.locked == LOCKED_HIDE) };

	delete shown.image;

	return shown;
};
