/*
 * Copyright (c) 2026, Stanislav Sedov <stas@deglitch.com>
 * SPDX-License-Identifier: BSD-2-Clause
 */

#ifndef ERX_NET_FRAME_TERM_H
#define ERX_NET_FRAME_TERM_H

#include <stdbool.h>
#include <stddef.h>

#include "erl_nif.h"
#include "erx_tcp_cut.h"

/*
 * The shapes of a frame as erx_net_driver's transmit/2 hands it to a transport that finishes
 * in its copy (docs/design-network-stack.md, "Each transport's cut"), read once for every NIF
 * that takes them: the tap NIF beside this file and the device NIF's post_frame
 * (otp/erts/emulator/nifs/erxos/erx_device_nif.c). Only the terms' shapes are read here: a
 * frame's iodata is walked by the NIF that copies it, a delayed frame's offsets are checked
 * against the frame's size there, and every length and field width of a run is
 * erx_tcp_cut_plan's to check.
 */

typedef enum erx_net_frame_kind {
	ERX_NET_FRAME_PLAIN,	/* iodata */
	ERX_NET_FRAME_DELAYED,	/* {csum, Start, Field, Iodata} */
	ERX_NET_FRAME_RUN,	/* erx_net_frame.hrl's #run{}, for erx_net_run_term */
	ERX_NET_FRAME_BAD	/* a tuple of any other shape */
} erx_net_frame_kind_t;

/* A run term's arity: {run, Link, Template, Seq, Ack, Flags, Win, Ts, Seg, Payload}. */
#define ERX_NET_RUN_ARITY	10

/*
 * What a frame term is. A delayed frame gives its Iodata in *iodata and its offsets in *start
 * and *field; a plain frame is its own *iodata.
 */
static inline erx_net_frame_kind_t
erx_net_frame_term(ErlNifEnv *env, ERL_NIF_TERM term, ERL_NIF_TERM *iodata, unsigned *start,
    unsigned *field)
{
	const ERL_NIF_TERM *parts;
	int arity;

	*iodata = term;
	if (!enif_get_tuple(env, term, &arity, &parts))
		return (ERX_NET_FRAME_PLAIN);
	if (arity == ERX_NET_RUN_ARITY && enif_is_identical(parts[0], enif_make_atom(env, "run")))
		return (ERX_NET_FRAME_RUN);
	if (arity != 4 || !enif_is_identical(parts[0], enif_make_atom(env, "csum")) ||
	    !enif_get_uint(env, parts[1], start) || !enif_get_uint(env, parts[2], field))
		return (ERX_NET_FRAME_BAD);
	*iodata = parts[3];
	return (ERX_NET_FRAME_DELAYED);
}

/*
 * A run term, one erx_net_frame_term calls ERX_NET_FRAME_RUN, into run, with its payload's
 * binaries in pieces, which has room for ERX_TCP_CUT_PIECES_MAX. False for a field of another
 * type or a payload of more binaries than pieces holds.
 */
static inline bool
erx_net_run_term(ErlNifEnv *env, ERL_NIF_TERM term, erx_tcp_run_t *run, erx_tcp_cut_piece_t *pieces)
{
	const ERL_NIF_TERM *parts, *ts;
	ERL_NIF_TERM head, tail;
	ErlNifBinary link, headers, piece;
	unsigned seq, ack, flags, win, seg, tsval = 0, tsecr = 0;
	size_t npieces = 0;
	int arity;
	bool has_ts;

	if (!enif_get_tuple(env, term, &arity, &parts) || arity != ERX_NET_RUN_ARITY ||
	    !enif_inspect_binary(env, parts[1], &link) || !enif_inspect_binary(env, parts[2], &headers) ||
	    !enif_get_uint(env, parts[3], &seq) || !enif_get_uint(env, parts[4], &ack) ||
	    !enif_get_uint(env, parts[5], &flags) || !enif_get_uint(env, parts[6], &win) ||
	    !enif_get_uint(env, parts[8], &seg))
		return (false);
	has_ts = !enif_is_identical(parts[7], enif_make_atom(env, "none"));
	if (has_ts && (!enif_get_tuple(env, parts[7], &arity, &ts) || arity != 2 ||
	    !enif_get_uint(env, ts[0], &tsval) || !enif_get_uint(env, ts[1], &tsecr)))
		return (false);
	for (tail = parts[9]; enif_get_list_cell(env, tail, &head, &tail); npieces++) {
		if (npieces == ERX_TCP_CUT_PIECES_MAX || !enif_inspect_binary(env, head, &piece))
			return (false);
		pieces[npieces] = (erx_tcp_cut_piece_t){ .data = piece.data, .length = piece.size };
	}
	if (!enif_is_empty_list(env, tail))
		return (false);
	*run = (erx_tcp_run_t){ .link = link.data, .link_length = link.size, .headers = headers.data,
	    .headers_length = headers.size, .seq = seq, .ack = ack, .flags = flags, .win = win,
	    .has_ts = has_ts, .tsval = tsval, .tsecr = tsecr, .seg = seg, .pieces = pieces,
	    .npieces = npieces };
	return (true);
}

#endif
