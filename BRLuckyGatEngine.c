// BRLuckyGatEngine.c
// EZCompleteUI — Lucky Gat (행운의 갓) slot. See the header for the rules.
//
// NOTE: the server (ez-lucky-gat-spin) is
// the authority for every real spin. This file is the reference the edge
// function was ported from, and the app uses it only for the pay table
// shown to the player. Keep the tables below identical to the TypeScript.

#include "BRLuckyGatEngine.h"
#include <string.h>

#ifdef __APPLE__
#include <stdlib.h>
#endif

// ── Paylines ────────────────────────────────────────────────────────────────
// Row used on each of the five reels, 0 = top, 1 = middle, 2 = bottom.
static const int kPaylines[LG_MAX_LINES][LG_REELS] = {
    {1,1,1,1,1},   // 1  middle
    {0,0,0,0,0},   // 2  top
    {2,2,2,2,2},   // 3  bottom
    {0,1,2,1,0},   // 4  V
    {2,1,0,1,2},   // 5  inverted V
    {0,0,1,2,2},   // 6  descending step
    {2,2,1,0,0},   // 7  ascending step
    {1,0,0,0,1},   // 8  top cup
    {1,2,2,2,1}    // 9  bottom cup
};

int LGPaylineRow(int line, int reel) {
    if (line < 0 || line >= LG_MAX_LINES || reel < 0 || reel >= LG_REELS) return 1;
    return kPaylines[line][reel];
}

// ── Symbol weights (per cell, scatter handled separately) ───────────────────
//                                      lantern fan bamboo plum koi jade ingot dragon
static const int kWeights[LGSymbolGat] = { 26,    22,  19,    16,  12,  8,    5,    3 };

// Probability of a hat on any given cell, in 1/10000ths. 336 makes the
// bonus (3+ gats anywhere) trigger about once every 78 spins.
#ifndef LG_SCATTER_PER_10000
#define LG_SCATTER_PER_10000 336
#endif

// ── Paytable: pays in line bets for 3 / 4 / 5 of a kind ─────────────────────
static const int kPay[LGSymbolGat][3] = {
    /* lantern */ {  11,   30,   98 },
    /* fan     */ {  15,   41,  125 },
    /* bamboo  */ {  20,   55,  160 },
    /* plum    */ {  26,   75,  213 },
    /* koi     */ {  41,  123,  338 },
    /* jade    */ {  69,  214,  640 },
    /* ingot   */ { 129,  405, 1290 },
    /* dragon  */ { 258,  854, 3200 }
};

int LGPayoutUnits(int symbol, int matches) {
    if (symbol < 0 || symbol >= LGSymbolGat || matches < 3 || matches > 5) return 0;
    return kPay[symbol][matches - 3];
}

uint32_t LGDefaultRandom(uint32_t upper, void *context) {
    (void)context;
    if (upper <= 1) return 0;
#ifdef __APPLE__
    return arc4random_uniform(upper);
#else
    static uint64_t s = 0x9E3779B97F4A7C15ULL;
    s ^= s << 13; s ^= s >> 7; s ^= s << 17;
    return (uint32_t)((s >> 11) % upper);
#endif
}

static int RandomPlainSymbol(LGRandomFn rng, void *ctx) {
    int total = 0;
    for (int i = 0; i < LGSymbolGat; i++) total += kWeights[i];
    int roll = (int)rng((uint32_t)total, ctx);
    for (int i = 0; i < LGSymbolGat; i++) {
        if (roll < kWeights[i]) return i;
        roll -= kWeights[i];
    }
    return LGSymbolLantern;
}

void LGGenerateSpin(LGSpinResult *out, int activeLines, bool freeSpin,
                    LGRandomFn rng, void *ctx) {
    (void)freeSpin;
    if (!rng) rng = LGDefaultRandom;
    memset(out, 0, sizeof(*out));
    if (activeLines < 1) activeLines = 1;
    if (activeLines > LG_MAX_LINES) activeLines = LG_MAX_LINES;
    out->activeLines = activeLines;
    for (int line = 0; line < LG_MAX_LINES; line++) out->lineSymbol[line] = -1;

    // 1. Fill the board. A hat may land on any cell, including several rows
    //    of the same reel.
    int gatCells[LG_REELS * LG_ROWS][2];
    int gats = 0;
    for (int r = 0; r < LG_REELS; r++) {
        for (int row = 0; row < LG_ROWS; row++) {
            if ((int)rng(10000, ctx) < LG_SCATTER_PER_10000) {
                out->grid[r][row] = LGSymbolGat;
                gatCells[gats][0] = r; gatCells[gats][1] = row; gats++;
            } else {
                out->grid[r][row] = RandomPlainSymbol(rng, ctx);
            }
        }
    }

    // 2. Enforce the board-wide cap of five gats. Surplus gats are chosen at
    //    random and turned into ordinary symbols.
    while (gats > LG_MAX_SCATTERS) {
        int pick = (int)rng((uint32_t)gats, ctx);
        out->grid[gatCells[pick][0]][gatCells[pick][1]] = RandomPlainSymbol(rng, ctx);
        gatCells[pick][0] = gatCells[gats - 1][0];
        gatCells[pick][1] = gatCells[gats - 1][1];
        gats--;
    }
    out->scatterCount = gats;
    for (int i = 0; i < gats; i++) out->scatterPerReel[gatCells[i][0]]++;

    // 3. Score the active lines. Gats are scatters, so they never form or
    //    extend a line.
    for (int line = 0; line < activeLines; line++) {
        int first = out->grid[0][LGPaylineRow(line, 0)];
        if (first == LGSymbolGat) continue;
        int run = 1;
        for (int reel = 1; reel < LG_REELS; reel++) {
            int s = out->grid[reel][LGPaylineRow(line, reel)];
            if (s != first) break;
            run++;
        }
        int pay = LGPayoutUnits(first, run);
        if (pay > 0) {
            out->lineSymbol[line] = first;
            out->lineMatches[line] = run;
            out->linePayUnits[line] = pay;
            out->totalPayUnits += pay;
            out->winningLineCount++;
        }
    }

    out->freeSpinsAwarded = LGFreeSpinsForScatters(out->scatterCount, rng, ctx);
}

int LGFreeSpinsForScatters(int scatterCount, LGRandomFn rng, void *ctx) {
    if (!rng) rng = LGDefaultRandom;
    switch (scatterCount) {
        case 3: return 5  + (int)rng(4, ctx);   // 5...8
        case 4: return 14 + (int)rng(3, ctx);   // 14...16
        case 5: return 25 + (int)rng(6, ctx);   // 25...30
        default: return 0;
    }
}

void LGShuffleMultiplierCards(int cards[3], LGRandomFn rng, void *ctx) {
    if (!rng) rng = LGDefaultRandom;
    cards[0] = 2; cards[1] = 3; cards[2] = 5;
    for (int i = 2; i > 0; i--) {                       // Fisher-Yates
        int j = (int)rng((uint32_t)(i + 1), ctx);
        int t = cards[i]; cards[i] = cards[j]; cards[j] = t;
    }
}
