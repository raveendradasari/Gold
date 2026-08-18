//+------------------------------------------------------------------+
//|                                          bot4algo_xauusd.mq5     |
//|                                       Copyright 2026, Bot4Algo   |
//|                                                                  |
//|  Spec: FirstRedFib "the ladder"                                  |
//|                                                                  |
//|  Everything is decided on the CLOSE of an M30 candle. The v1     |
//|  tick entry and M1 full-candle flip are gone.                    |
//|                                                                  |
//|  LINES  (rung 0)                                                 |
//|    First RED closed M30 candle of the broker day:                |
//|      UPPER = Low + 0.50 x range,  LOWER = Low + 0.44 x range     |
//|                                                                  |
//|  LADDER                                                          |
//|    upLevels = previous-day highs above UPPER (running maxima,    |
//|               walking back day by day)                           |
//|    dnLevels = previous-day lows  below LOWER (running minima)    |
//|    These price levels ARE the ladder - they exist whether or     |
//|    not an order ever filled at them.                             |
//|                                                                  |
//|  CONFIRMATION  the WHOLE candle beyond the level, wick included:  |
//|      LOW above it for up, HIGH below it for down. A close beyond  |
//|      with a wick back through does NOT confirm.                   |
//|                                                                  |
//|  TIMEFRAMES  M30 is used ONLY at the red candle / band, where a   |
//|      deliberate wait is wanted. Everything after the first T/P -  |
//|      ladder entries and flips - runs on M2 so a move is not lost  |
//|      waiting half an hour.                                        |
//|                                                                  |
//|  FIRST TRADE (rung 0):  confirmed M30 candle beyond the band      |
//|      -> IMMEDIATE market order, T/P = first ladder level.        |
//|                                                                  |
//|  AFTER A WIN: the hit level is the rung. A confirmed M2 candle    |
//|    beyond the rung -> IMMEDIATE market order right there, T/P =   |
//|    the next level. No pending limits, no retest wait. If the      |
//|    candle already cleared further levels the rung walks to the    |
//|    highest cleared one first.                                     |
//|                                                                  |
//|  FLIP (position open): M30 close beyond the direction line       |
//|    (the rung; band positions use the opposite band line)         |
//|      -> close at a loss, IMMEDIATE market reverse. The lot GROWS  |
//|         BY InpLotStep each flip (0.10, 0.20, 0.30, 0.40 ...) -    |
//|         arithmetic, not doubling, so an uncapped chain stays      |
//|         survivable. A win resets it to InpStartLot.               |
//|    T/P = next structure in the new direction (ladder memory).    |
//|    Win resets the lot.  NO stop loss, NO flip cap (spec 8.1).    |
//|                                                                  |
//|  DAY ROLLOVER: ladder, pending orders, owed flips - all wiped.   |
//|    Open position when the new lines appear:                      |
//|      BUY  above the new UPPER -> continue, fresh walk-back T/P   |
//|      else close (no flip, no x2) - everything restarts normal.   |
//|      SELL mirror against LOWER.                                  |
//|                                                                  |
//|  ROBUSTNESS (carried from the v1 adversarial review)             |
//|    - every close/open verified by retcode, partials handled      |
//|    - orphan positions re-adopted within one tick                 |
//|    - vanished positions classified from deal history             |
//|      (server-TP fill advances the rung)                          |
//|    - unsynchronised history treated as UNKNOWN, retried          |
//|    - owed flips persisted and retried across restarts            |
//+------------------------------------------------------------------+
#property copyright "Copyright 2026, Bot4Algo"
#property link      ""
//--- ONE place for the build number. The panel prints it, so which .ex5 is
//    actually loaded is readable off the chart - no properties dialog, no
//    guessing whether a new file reached the right terminal folder.
#define  EA_VER "2.53"
#property version   EA_VER
#property strict

#include <Trade\Trade.mqh>

//+------------------------------------------------------------------+
//| LICENCE - set these before compiling FOR EACH CLIENT              |
//|                                                                   |
//|  Hand the client the .ex5 ONLY. Handing over the .mq5 hands over   |
//|  these lines, and with them the licence.                          |
//|                                                                   |
//|  The clock is TimeCurrent() - the BROKER's time. TimeLocal() is    |
//|  the client's own PC clock and they can wind it back.             |
//|                                                                   |
//|  Nothing about the trading logic changes. A dead licence simply    |
//|  stops the EA: it will not load, and if it expires while running   |
//|  it stops acting from the next bar.                               |
//+------------------------------------------------------------------+
#define LICENSE_ENABLED   true
#define LICENSE_LOGIN     34580656              // allowed MT5 account
#define LICENSE_EXPIRY    D'2026.12.31 23:59:00'    // last valid moment
#define LICENSE_WARN_DAYS 1                         // warn this many days ahead

//+------------------------------------------------------------------+
//| INPUTS                                                            |
//+------------------------------------------------------------------+
input group "=== Lines / ladder ==="
input ENUM_TIMEFRAMES InpCandleTF   = PERIOD_M30;  // Source candle + BAND decisions
input ENUM_TIMEFRAMES InpLadderTF   = PERIOD_M2;   // LADDER rung decisions (after a T/P) 
input ENUM_TIMEFRAMES InpFlipTF     = PERIOD_M2;   // FLIP confirmation
input double InpLevel1              = 0.44;        // band level 1
input double InpLevel2              = 0.50;        // band level 2
input int    InpMaxTPDaysBack       = 90;          // ladder window (days)
input double InpMinLevelGap         = 0.0;         // ignore a level this close to
                                                   // another. 0 = AUTO, scaled to
                                                   // the instrument's own price
                                                   // (0.0909% - the 4.0 that suits
                                                   // gold at 4400, and 0.06 for
                                                   // silver at 65). A fixed 4.0 on
                                                   // silver is 6% of price and
                                                   // erases the whole ladder.
#define  LEVEL_GAP_PCT 0.000909

input group "=== Money ==="
input double InpStartLot            = 0.10;        // fresh / limit entry lot
input double InpLotStep             = 0.10;        // ADDED per flip (0.10,0.20,0.30,...)
input int    InpMaxFlips            = 0;           // flips per chain, 0 = unlimited
input double InpMaxLot              = 0.0;         // absolute lot ceiling, 0 = off

input group "=== Orders ==="
input bool   InpServerTP            = true;        // attach T/P broker-side

input group "=== Display / log ==="
input bool   InpShowPanel           = true;
input int    InpPanelFont           = 7;
input bool   InpLogTrades           = true;
input bool   InpVerbose             = true;        // log every M30 decision
input long   InpMagic               = 770707;      // magic number

//+------------------------------------------------------------------+
//| GLOBALS                                                           |
//+------------------------------------------------------------------+
CTrade   g_trade;
string   g_symbol;
int      g_digits;
double   g_eps;                // level-comparison tolerance

//--- day / lines
bool     g_haveLines = false;
double   g_upper     = 0;
double   g_lower     = 0;
datetime g_srcTime   = 0;
datetime g_dayStart  = 0;
bool     g_overnightChecked = false;   // continue/close done for today?

//--- ladder: EVERY daily high above the band / low below it inside the
//    window, nearest-first. Not running extrema - a level must not be
//    discarded just because an older day reached further.
#define  MAX_LEV 200
//--- how many level captions the refresher walks; must cover DrawLevels
#define  LABEL_SLOTS 10
double   g_upLev[MAX_LEV];  int g_upCount = 0;    // ascending
double   g_dnLev[MAX_LEV];  int g_dnCount = 0;    // descending
//--- which day each level came from, so the chart can name it
datetime g_upDay[MAX_LEV];
datetime g_dnDay[MAX_LEV];
//--- the live level-dedupe distance: the input, or auto-scaled to the symbol
double   g_levelGap = 0;
bool     g_ladderReady = false;

//--- rung: the current pivot
#define  RK_BAND  0
#define  RK_LEVEL 1
int      g_rungKind  = RK_BAND;
double   g_rungPrice = 0;      // meaningful when RK_LEVEL
datetime g_rungTime  = 0;      // when this rung was established. A candle that
                               // closed BEFORE the rung existed cannot confirm
                               // it - without this, the M2 bar that was running
                               // when a T/P filled (always on the losing side of
                               // the level the T/P just paid at) opens an
                               // instant counter-trade.

//--- open position (ours)
bool     g_havePos     = false;
ulong    g_posTicket   = 0;
long     g_posId       = 0;
int      g_posDir      = 0;
double   g_posLot      = 0;
double   g_posEntry    = 0;
datetime g_posOpenTime = 0;
double   g_posTarget   = 0;    // >0 target | 0 none (flip-only)
bool     g_noTPAlerted = false;

//--- owed flip (close done, reverse open still due)
int      g_pendingDir    = 0;
double   g_pendingLot    = 0;
double   g_pendingTarget = 0;
datetime g_lastPendingTry  = 0;
datetime g_lastMarginAlert = 0;

//--- state stashed when history was not ready at load
datetime g_savedDay      = 0;
int      g_savedRungKind = RK_BAND;
double   g_savedRungPrice= 0;
int      g_savedPendDir  = 0;
double   g_savedPendLot  = 0;
double   g_savedPendTgt  = 0;
int      g_savedFlips    = 0;
bool     g_savedHalt     = false;

//--- deferral counter: a vanished position whose closing deal has not
//    reached history yet must not be misclassified as an external close
datetime g_goneSince     = 0;   // when the position was first seen missing

//--- restored from the state file: the live position's target. Without it a
//    restart of a position that has no server-side TP loses its target
//    entirely - no win is ever registered and the chain never resets.
long     g_savedPosIdLive  = 0;
double   g_savedPosTgtLive = 0;

//--- flips in the current chain; reset by a win or a day rollover
int      g_flipCount     = 0;
bool     g_chainHalted   = false;   // cap reached - no new entries today

//--- bookkeeping: one "last closed bar" marker per role
datetime g_lastM30    = 0;   // source timeframe (lines + band decisions)
datetime g_lastLadder = 0;   // ladder timeframe
datetime g_lastFlip   = 0;   // flip timeframe
string   g_stateFile, g_tradeFile;
string   g_pfx  = "FRE_";
string   g_ppfx = "FREP_";
string   g_lastAction = "init";

//--- licence: true while the EA may start NEW trades. False after expiry -
//    exits keep working, entries do not.
bool     g_licOK = true;

//--- ClosePos: the SERVER TOOK the close but it has not settled yet.
//    EMPTY_VALUE then means "not finished", NOT "rejected" - and the two
//    must never be confused, or every flip drops the reverse it owes.
bool     g_closeInFlight = false;

//+------------------------------------------------------------------+
//| LICENCE                                                           |
//+------------------------------------------------------------------+
//  Two separate outcomes, deliberately:
//
//    WRONG ACCOUNT  -> the EA refuses to load at all. It is not this
//                      client's software; there is nothing to wind down.
//
//    EXPIRED        -> the EA LOADS and winds down. It starts no new
//                      chain, but the take profit still works and the
//                      flip line still CLOSES (without opening a
//                      reverse). Refusing to load instead would leave a
//                      live position with no stop loss and nobody
//                      watching it - this system's only loss exit is
//                      the flip, so killing the EA outright is the one
//                      thing that must not happen while a trade is open.
//
//  Everything else in this file is untouched.
bool CheckExpiry(bool announce)
{
   if(!LICENSE_ENABLED) return true;
   datetime now = TimeCurrent();          // BROKER time, not the client's PC
   if(now <= 0) return true;              // no quote yet on a cold boot -
                                         // RecheckLicence catches it on the
                                         // first bar, before anything trades
   if(now >= LICENSE_EXPIRY) return false;

   if(announce)
   {
      int daysLeft = (int)((LICENSE_EXPIRY - now) / 86400);
      Print("[FRE] licence valid, ", daysLeft, " day(s) remaining (expires ",
            TimeToString(LICENSE_EXPIRY, TIME_DATE | TIME_MINUTES), ")");
      if(daysLeft <= LICENSE_WARN_DAYS)
         Alert("FirstRedFib licence expires ",
               TimeToString(LICENSE_EXPIRY, TIME_DATE | TIME_MINUTES),
               " - ", daysLeft, " day(s) left. Renew to keep trading.");
   }
   return true;
}

//--- returns false only for a wrong account. Sets g_licOK for the expiry.
bool ValidateLicence()
{
   if(!LICENSE_ENABLED)
   { Print("[FRE] LICENCE CHECK DISABLED (testing build)"); g_licOK = true; return true; }

   long login = AccountInfoInteger(ACCOUNT_LOGIN);
   if(login != LICENSE_LOGIN)
   {
      Print("[FRE] LICENCE: account ", login, " is not licensed (this build is "
            "for ", (long)LICENSE_LOGIN, ")");
      Alert("FirstRedFib is not licensed for account ", login,
            ". Licensed account: ", (long)LICENSE_LOGIN);
      return false;                       // wrong client - do not load
   }

   g_licOK = CheckExpiry(true);
   if(!g_licOK)
   {
      Print("[FRE] LICENCE EXPIRED on ",
            TimeToString(LICENSE_EXPIRY, TIME_DATE | TIME_MINUTES),
            " - winding down: no new trades, existing position still exits on "
            "its take profit or its flip line");
      Alert("FirstRedFib licence expired. No new trades - any open position "
            "will still be closed at its target or its flip line.");
   }
   return true;                           // loaded either way
}

//--- called once a day from OnTick, so an expiry that arrives while the EA
//    is running is caught at the next bar rather than at the next restart
void RecheckLicence()
{
   if(!g_licOK) return;
   if(CheckExpiry(false)) return;

   g_licOK = false;
   Print("[FRE] LICENCE EXPIRED while running - winding down");
   Alert("FirstRedFib licence expired. No new trades from now on.");
   g_lastAction = "licence expired";
   UpdatePanel();
}

//+------------------------------------------------------------------+
//| DAY START - broker D1 bar containing t. 0 = history not ready.    |
//+------------------------------------------------------------------+
datetime DayStartFor(datetime t)
{
   int d = iBarShift(g_symbol, PERIOD_D1, t, false);
   if(d < 0) return 0;
   return iTime(g_symbol, PERIOD_D1, d);
}

//+------------------------------------------------------------------+
//| LADDER - running maxima above UPPER / running minima below LOWER  |
//+------------------------------------------------------------------+
//--- insert v keeping the array sorted; skip it if an existing level is
//    within g_levelGap (clustered daily extremes are one level, and a
//    target a few cents away would only pay the spread)
//    `day` travels with the price so the chart can say WHICH day's extreme a
//    level is - a bare line gives no way to check it against the chart.
void InsertLevel(double &arr[], datetime &days[], int &count, double v,
                 datetime day, bool ascending)
{
   for(int i = 0; i < count; i++)
      if(MathAbs(arr[i] - v) < g_levelGap) return;
   if(count >= MAX_LEV) return;

   int pos = count;
   for(int i = 0; i < count; i++)
   {
      bool before = ascending ? (v < arr[i]) : (v > arr[i]);
      if(before) { pos = i; break; }
   }
   for(int i = count; i > pos; i--) { arr[i] = arr[i - 1]; days[i] = days[i - 1]; }
   arr[pos]  = v;
   days[pos] = day;
   count++;
}

void BuildLadder()
{
   g_upCount = 0;
   g_dnCount = 0;
   g_ladderReady = false;

   if(!g_haveLines) return;
   if(!SeriesInfoInteger(g_symbol, PERIOD_D1, SERIES_SYNCHRONIZED)) return;

   //--- keep levels clear of the band-snap tolerance so a real level can
   //    never be mistaken for the band itself
   //--- The dedupe distance IS the scale of the whole ladder: it also sets how
   //    far a level must clear the band before it counts at all. A value fixed
   //    for gold (4.0 at 4400 = 0.09%) is 6% of silver at 65, and every level
   //    within $4 of the band is thrown away - which is all of them. Scale it
   //    to the instrument unless the user pinned a number.
   g_levelGap = (InpMinLevelGap > 0)
                ? InpMinLevelGap
                : MathMax(g_upper * LEVEL_GAP_PCT,
                          SymbolInfoDouble(g_symbol, SYMBOL_POINT) * 10);

   double hiFloor = g_upper + 2 * g_eps + g_levelGap;
   double loCeil  = g_lower - 2 * g_eps - g_levelGap;

   for(int d = 1; d <= InpMaxTPDaysBack; d++)
   {
      if(iTime(g_symbol, PERIOD_D1, d) <= 0) { if(d == 1) return; break; }

      double   h  = iHigh(g_symbol, PERIOD_D1, d);
      double   l  = iLow (g_symbol, PERIOD_D1, d);
      datetime dt = iTime(g_symbol, PERIOD_D1, d);

      //--- EVERY qualifying extreme, nearest-first after sorting.
      //    A day whose low is 4280 must survive even though an older day
      //    reached 4180 - that is the level nearest the market.
      if(h > hiFloor) InsertLevel(g_upLev, g_upDay, g_upCount, h, dt, true);
      if(l < loCeil)  InsertLevel(g_dnLev, g_dnDay, g_dnCount, l, dt, false);
   }

   g_ladderReady = true;
   Print("[FRE] ladder (", InpMaxTPDaysBack, "d, gap ",
         DoubleToString(g_levelGap, g_digits),
         (InpMinLevelGap > 0 ? " fixed" : " auto = " +
          DoubleToString(LEVEL_GAP_PCT * 100, 4) + "% of " +
          DoubleToString(g_upper, g_digits)),
         ")  ", g_upCount, " up / ", g_dnCount, " dn - nearest first:");
   for(int i = 0; i < g_upCount && i < 6; i++)
      Print("[FRE]    UP  ", DoubleToString(g_upLev[i], g_digits),
            "   = HIGH of ", TimeToString(g_upDay[i], TIME_DATE));
   for(int i = 0; i < g_dnCount && i < 6; i++)
      Print("[FRE]    DN  ", DoubleToString(g_dnLev[i], g_digits),
            "   = LOW  of ", TimeToString(g_dnDay[i], TIME_DATE));
   DrawLevels();
}

//--- nearest structure strictly above p: down-rungs first (if p is below
//    the band), then the band's LOWER edge, then up-levels. 0 = none.
double NextStructUp(double p)
{
   double best = 0;
   if(p < g_lower - g_eps)
   {
      for(int i = 0; i < g_dnCount; i++)
         if(g_dnLev[i] > p + g_eps && (best == 0 || g_dnLev[i] < best)) best = g_dnLev[i];
      if(best == 0) best = g_lower;
      return best;
   }
   for(int i = 0; i < g_upCount; i++)
      if(g_upLev[i] > p + g_eps && (best == 0 || g_upLev[i] < best)) best = g_upLev[i];
   return best;
}

//--- mirror: nearest structure strictly below p. 0 = none.
double NextStructDown(double p)
{
   double best = 0;
   if(p > g_upper + g_eps)
   {
      for(int i = 0; i < g_upCount; i++)
         if(g_upLev[i] < p - g_eps && (best == 0 || g_upLev[i] > best)) best = g_upLev[i];
      if(best == 0) best = g_upper;
      return best;
   }
   for(int i = 0; i < g_dnCount; i++)
      if(g_dnLev[i] < p - g_eps && (best == 0 || g_dnLev[i] > best)) best = g_dnLev[i];
   return best;
}

//--- a T/P at a band edge makes the band the new rung, not a level
void SetRungFromPrice(double p)
{
   if(MathAbs(p - g_upper) <= 2 * g_eps || MathAbs(p - g_lower) <= 2 * g_eps)
   { g_rungKind = RK_BAND; g_rungPrice = 0; }
   else
   { g_rungKind = RK_LEVEL; g_rungPrice = p; }
   g_rungTime = TimeCurrent();
   SaveState();
}

//--- the price a market order of this direction will fill at. Every target
//    is measured from this, never from the confirming candle: the candle's
//    extreme can sit far behind the fill and a T/P behind the fill is no T/P.
double MarketPrice(int dir)
{
   double p = (dir > 0) ? SymbolInfoDouble(g_symbol, SYMBOL_ASK)
                        : SymbolInfoDouble(g_symbol, SYMBOL_BID);
   if(p <= 0)   // quote not available: fall back to the other side, then close
      p = (dir > 0) ? SymbolInfoDouble(g_symbol, SYMBOL_BID)
                    : SymbolInfoDouble(g_symbol, SYMBOL_ASK);
   if(p <= 0) p = iClose(g_symbol, InpLadderTF, 0);
   return p;
}

//--- drop back to rung 0 (the day band)
void SetRungBand()
{
   g_rungKind = RK_BAND;
   g_rungPrice = 0;
   g_rungTime = TimeCurrent();
   SaveState();
}

//+------------------------------------------------------------------+
//| LINES + day rollover + overnight rule                             |
//+------------------------------------------------------------------+
void UpdateLines()
{
   datetime dayStart = DayStartFor(TimeCurrent());
   if(dayStart == 0) { return; }                  // history not ready - keep old state

   if(dayStart != g_dayStart)
   {
      g_dayStart = dayStart;
      bool sameDayRestore = (g_savedDay != 0 && g_savedDay == dayStart);

      g_haveLines   = false;                   // lines/ladder rebuilt either way
      g_ladderReady = false;
      g_upCount = 0; g_dnCount = 0;

      if(sameDayRestore)
      {
         //--- restart within the SAME trading day (history was not ready at
         //    load). Nothing is wiped: the broker-side pendings belong to
         //    today, the rung and any owed flip carry on.
         g_rungKind  = g_savedRungKind;
         g_rungPrice = g_savedRungPrice;
         g_rungTime  = TimeCurrent();       // restarted now: no pre-attach candle
         g_flipCount = g_savedFlips;
         g_chainHalted = g_savedHalt;
         g_overnightChecked = true;
         //--- a position and an owed reverse cannot both be real: the reverse
         //    is what REPLACES the position. Restoring both let the pending
         //    fire as a blind market order after the position won.
         if(!g_havePos && g_savedPendDir != 0 && g_savedPendLot > 0)
         {
            g_pendingDir    = g_savedPendDir;
            g_pendingLot    = g_savedPendLot;
            g_pendingTarget = g_savedPendTgt;
            Print("[FRE] owed flip restored from stash");
         }
         Print("[FRE] same-day restart: rung restored");
      }
      else
      {
         //--- genuine NEW DAY: everything of the old day is wiped
         g_overnightChecked = false;
         CancelPendingOrders("day rollover");
         if(g_pendingDir != 0)
         {
            Print("[FRE] owed flip dropped at day rollover (chain does not cross days)");
            g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
         }
         g_rungKind = RK_BAND; g_rungPrice = 0; g_rungTime = TimeCurrent();
         g_flipCount = 0;                   // fresh chain, fresh day
         g_chainHalted = false;
         g_lastAction = "new day - waiting for red candle";
      }

      g_savedDay = 0; g_savedPendDir = 0; g_savedPendLot = 0; g_savedPendTgt = 0;
      g_savedFlips = 0; g_savedHalt = false;
      SaveState();
   }

   //--- find today's first red CLOSED source candle
   int startBar = iBarShift(g_symbol, InpCandleTF, dayStart, false);
   if(startBar < 0) return;

   int found = -1;
   for(int b = startBar; b >= 1; b--)
   {
      datetime t = iTime(g_symbol, InpCandleTF, b);
      if(t <= 0)        continue;
      if(t <  dayStart) continue;
      if(iClose(g_symbol, InpCandleTF, b) < iOpen(g_symbol, InpCandleTF, b))
      { found = b; break; }
   }
   if(found < 0) return;

   double hi  = iHigh(g_symbol, InpCandleTF, found);
   double lo  = iLow (g_symbol, InpCandleTF, found);
   double rng = hi - lo;
   if(rng <= 0) return;

   double p1 = lo + InpLevel1 * rng;
   double p2 = lo + InpLevel2 * rng;
   double upper = MathMax(p1, p2);
   double lower = MathMin(p1, p2);
   datetime ct  = iTime(g_symbol, InpCandleTF, found);

   bool fresh = (!g_haveLines || upper != g_upper || lower != g_lower || ct != g_srcTime);
   if(fresh)
   {
      g_upper = upper; g_lower = lower; g_srcTime = ct;
      g_haveLines = true;
      Print("[FRE] RED source candle ", TimeToString(ct, TIME_DATE | TIME_MINUTES),
            "  H ", DoubleToString(hi, g_digits), " L ", DoubleToString(lo, g_digits),
            "  ->  UPPER ", DoubleToString(g_upper, g_digits),
            "  LOWER ", DoubleToString(g_lower, g_digits),
            "   (no entry on this candle - next M30 close decides)");
      DrawLines();
   }

   if(!g_ladderReady) BuildLadder();

   //--- OVERNIGHT rule: once, when the day's lines first exist.
   //    (OvernightDecision clears the flag again if its close did not fill,
   //    so a failed close IS retried.)
   if(!g_overnightChecked && g_haveLines && g_ladderReady)
   {
      g_overnightChecked = true;

      //--- a rung restored before the lines existed could not be band-snapped;
      //    re-snap now that the lines are known (offline-TP restart path)
      if(g_rungKind == RK_LEVEL) SetRungFromPrice(g_rungPrice);

      if(g_havePos) OvernightDecision();
      SaveState();
   }
}

//--- continue above the new line (fresh walk-back T/P) or close flat
void OvernightDecision()
{
   double bid = SymbolInfoDouble(g_symbol, SYMBOL_BID);

   bool keep = (g_posDir > 0) ? (bid > g_upper + g_eps)
                              : (bid < g_lower - g_eps);
   if(keep)
   {
      double refPrice = (g_posDir > 0) ? MathMax(g_posEntry, bid)
                                       : MathMin(g_posEntry, bid);
      g_posTarget = (g_posDir > 0) ? NextStructUp(refPrice) : NextStructDown(refPrice);
      g_noTPAlerted = false;
      AfterTargetDerived();
      g_lastAction = "overnight continue";
      Print("[FRE] overnight ", (g_posDir > 0 ? "BUY" : "SELL"),
            " continued, fresh target ",
            (g_posTarget > 0 ? DoubleToString(g_posTarget, g_digits) : "NONE"));
      LogRow("hold", g_posDir, g_posLot, g_posEntry, g_posTarget, "overnight_continue", 0);
   }
   else
   {
      Print("[FRE] overnight position not beyond the new line - closing, no flip");
      double p = ClosePos("overnight");
      if(p == EMPTY_VALUE)
      {
         g_overnightChecked = false;      // so the guarded block retries
         Print("[FRE] overnight close did not fill - will retry");
      }
      else
         g_lastAction = StringFormat("overnight close %+.2f", p);
   }
   UpdatePanel();
}

//+------------------------------------------------------------------+
//| Lot / position helpers (v1 machinery)                             |
//+------------------------------------------------------------------+
double NormalizeLot(double lot)
{
   double mn = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MIN);
   double mx = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_MAX);
   double st = SymbolInfoDouble(g_symbol, SYMBOL_VOLUME_STEP);
   if(st <= 0) st = 0.01;
   lot = MathRound(lot / st) * st;
   if(lot < mn) lot = mn;
   if(lot > mx) lot = mx;
   return NormalizeDouble(lot, 2);
}

bool FindOurPosition(ulong &ticket, long &id, int &dir, double &lot,
                     double &entry, datetime &opened, double &tp)
{
   for(int i = PositionsTotal() - 1; i >= 0; i--)
   {
      ulong t = PositionGetTicket(i);
      if(t == 0) continue;
      if(PositionGetInteger(POSITION_MAGIC) != InpMagic) continue;
      if(PositionGetString(POSITION_SYMBOL) != g_symbol) continue;

      ticket = t;
      id     = PositionGetInteger(POSITION_IDENTIFIER);
      dir    = (PositionGetInteger(POSITION_TYPE) == POSITION_TYPE_BUY) ? 1 : -1;
      lot    = PositionGetDouble(POSITION_VOLUME);
      entry  = PositionGetDouble(POSITION_PRICE_OPEN);
      opened = (datetime)PositionGetInteger(POSITION_TIME);
      tp     = PositionGetDouble(POSITION_TP);
      return true;
   }
   return false;
}

void AfterTargetDerived()
{
   if(g_posTarget > 0) { TrySetServerTP(); return; }
   if(!g_noTPAlerted)
   {
      g_noTPAlerted = true;
      Print("[FRE] WARNING: no T/P structure for ", (g_posDir > 0 ? "BUY" : "SELL"),
            " @ ", DoubleToString(g_posEntry, g_digits), " - flip is the only exit");
      Alert("FirstRedFib: no T/P - flip-only exit");
   }
}

void TrySetServerTP()
{
   if(!InpServerTP || !g_havePos || g_posTarget <= 0) return;
   if(!PositionSelectByTicket(g_posTicket)) return;

   double point   = SymbolInfoDouble(g_symbol, SYMBOL_POINT);
   double minDist = SymbolInfoInteger(g_symbol, SYMBOL_TRADE_STOPS_LEVEL) * point;
   if(MathAbs(PositionGetDouble(POSITION_TP) - g_posTarget) < point) return;

   double ref = (g_posDir > 0) ? SymbolInfoDouble(g_symbol, SYMBOL_BID)
                               : SymbolInfoDouble(g_symbol, SYMBOL_ASK);
   bool far = (g_posDir > 0) ? (g_posTarget - ref > minDist)
                             : (ref - g_posTarget > minDist);
   if(!far)
   { Print("[FRE] server TP too close to market - code-managed only"); return; }

   if(g_trade.PositionModify(g_posTicket, 0.0, g_posTarget))
      Print("[FRE] server TP set at ", DoubleToString(g_posTarget, g_digits));
   else
      Print("[FRE] server TP rejected (", g_trade.ResultRetcode(), ") - code-managed");
}

void AdoptPosition(ulong ticket, long id, int dir, double lot, double entry,
                   datetime opened, double serverTP, string how,
                   double forceTarget = 0)
{
   g_havePos     = true;
   g_posTicket   = ticket;
   g_posId       = id;
   g_posDir      = dir;
   g_posLot      = lot;
   g_posEntry    = entry;
   g_posOpenTime = opened;
   g_noTPAlerted = false;
   g_goneSince   = 0;

   //--- target priority: the caller's explicit ladder target, then the
   //    position's own server TP, then a derivation from the rung
   if(forceTarget > 0)
      g_posTarget = forceTarget;
   else if(serverTP > 0)
      g_posTarget = serverTP;
   else if(g_ladderReady)
   {
      double basis = (g_rungKind == RK_LEVEL) ? g_rungPrice
                    : ((dir > 0) ? g_upper : g_lower);
      g_posTarget = (dir > 0) ? NextStructUp(MathMax(basis, entry))
                              : NextStructDown(MathMin(basis, entry));
   }
   else
      g_posTarget = 0;

   //--- a target on the wrong side of the entry is not a target: it would
   //    fire CheckTP instantly and burn the spread. Treat as none.
   if(g_posTarget > 0 &&
      ((dir > 0 && g_posTarget <= entry + g_eps) ||
       (dir < 0 && g_posTarget >= entry - g_eps)))
   {
      Print("[FRE] target ", DoubleToString(g_posTarget, g_digits),
            " is behind the ", (dir > 0 ? "BUY" : "SELL"), " entry ",
            DoubleToString(entry, g_digits), " - treating as NONE");
      g_posTarget = 0;
   }

   Print("[FRE] ", how, " ", (dir > 0 ? "BUY " : "SELL "), DoubleToString(lot, 2),
         " @ ", DoubleToString(entry, g_digits),
         "  target ", (g_posTarget > 0 ? DoubleToString(g_posTarget, g_digits) : "NONE"));
   AfterTargetDerived();
   SaveState();
}

//+------------------------------------------------------------------+
//| Vanished position: classify. A TP fill ADVANCES THE RUNG.         |
//+------------------------------------------------------------------+
void OnPositionGone()
{
   bool   tpFill     = false;
   bool   classified = false;      // an OUT deal was actually found
   double profit     = 0;

   if(g_posId > 0 && HistorySelectByPosition(g_posId))
   {
      int n = HistoryDealsTotal();
      for(int i = 0; i < n; i++)
      {
         ulong d = HistoryDealGetTicket(i);
         if(d == 0) continue;
         profit += HistoryDealGetDouble(d, DEAL_PROFIT)
                 + HistoryDealGetDouble(d, DEAL_SWAP)
                 + HistoryDealGetDouble(d, DEAL_COMMISSION);
         long e = HistoryDealGetInteger(d, DEAL_ENTRY);
         if(e == DEAL_ENTRY_OUT || e == DEAL_ENTRY_OUT_BY)
         {
            classified = true;
            if(HistoryDealGetInteger(d, DEAL_REASON) == DEAL_REASON_TP)
               tpFill = true;
         }
      }
   }

   //--- the closing deal may lag the position's disappearance by a moment;
   //    calling that "external" would leave the rung behind after a TP win.
   //    Defer a few ticks before giving up on classification.
   //    Wall-clock, not a tick count: 30 gold ticks can pass in 3 seconds,
   //    which is shorter than a history resync after a reconnect. Giving up
   //    early would call a server-TP win an "external close" - the chain
   //    would not reset and the ladder would re-trade the level it just won.
   if(!classified)
   {
      if(g_goneSince == 0) g_goneSince = TimeCurrent();
      if(TimeCurrent() - g_goneSince < 15)
         return;                   // g_havePos stays true; retried next tick
   }
   g_goneSince = 0;

   int    dir    = g_posDir;
   double target = g_posTarget;

   if(tpFill)
   {
      g_lastAction = (dir > 0 ? "BUY" : "SELL") + StringFormat(" TP %+.2f", profit);
      Print("[FRE] server TP filled: ", g_lastAction);
      LogRow("close", dir, g_posLot, g_posEntry, target, "tp_server", profit);
   }
   else
   {
      Print("[FRE] position gone (external) profit ", DoubleToString(profit, 2));
      g_lastAction = "external close";
      LogRow("close", dir, g_posLot, g_posEntry, target, "external", profit);
   }

   g_havePos = false; g_posTicket = 0; g_posId = 0;
   g_posTarget = 0;   g_noTPAlerted = false;

   //--- DO NOT wipe an owed reverse here. g_pendingDir is only ever set by
   //    EvalFlip immediately before its own close, so a position vanishing
   //    while one is owed IS that close completing - even when the close
   //    reported a failure it did not have. Clearing it undid the flip:
   //    the chain then re-entered through EvalLadder at InpStartLot.
   //    Live 2026-08-17: BUY 0.10 cut for -163.10, the reverse should have
   //    been SELL 0.20 and opened as "ladder SELL 0.10".
   if(tpFill)
   { g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0; }

   //--- THE CHAIN IS OVER, HOWEVER IT ENDED. The counter used to reset only on
   //    a take-profit win, so a manual close or a broker stop-out left it
   //    standing. The next entry then looked right - a clean InpStartLot on
   //    the panel - but its FIRST flip read the dead chain's depth:
   //        newLot = InpStartLot + InpLotStep * (g_flipCount + 1)
   //    After a hand-closed flip 6, a "fresh" 0.10 chain flipped to 0.80
   //    instead of 0.20, and five more flips cost 5.00 lots against 2.00.
   //--- and the chain is only over when nothing is still owed
   if(g_pendingDir == 0) g_flipCount = 0;
   if(tpFill && target > 0)
      SetRungFromPrice(target);               // only a win climbs the ladder
   SaveState();
   UpdatePanel();
}

void SyncPosition()
{
   ulong t; long id; int d; double l, e, tp; datetime o;
   bool found = FindOurPosition(t, id, d, l, e, o, tp);

   if(g_havePos && !found) { OnPositionGone(); return; }

   if(g_havePos && found)
   {
      if(t != g_posTicket)
      {
         //--- the first match is not our tracked ticket
         if(PositionSelectByTicket(g_posTicket))
         {
            //--- TWO of our positions exist - must never happen; alert and
            //    touch nothing (manual intervention required)
            static datetime lastTwoAlert = 0;
            if(TimeCurrent() - lastTwoAlert >= 300)
            {
               lastTwoAlert = TimeCurrent();
               Print("[FRE] ERROR: two positions with our magic exist (",
                     g_posTicket, " and ", t, ")");
               Alert("FirstRedFib: TWO positions open - close one manually");
            }
            return;
         }
         OnPositionGone();          // tracked one is gone; other adopts next tick
         return;
      }

      if(l != g_posLot)
      {
         Print("[FRE] volume changed ", DoubleToString(g_posLot, 2),
               " -> ", DoubleToString(l, 2));
         g_posLot = l; SaveState();
      }

      //--- no pending limit may coexist with an open position
      ulong ot; int od; double op, otp;
      if(FindOurOrder(ot, od, op, otp))
         CancelPendingOrders("position open");
      return;
   }

   if(!g_havePos && found)
   {
      if(g_pendingDir != 0)          // owed open evidently succeeded
      {
         //--- whoever CLEARS the pending counts the flip. Exactly one of
         //    EvalFlip / RetryPendingFlip / here ever does, so no double count.
         g_flipCount++;
         Print("[FRE] flip ", g_flipCount, " (adopted late)  lot ",
               DoubleToString(g_pendingLot, 2));
         g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
      }
      AdoptPosition(t, id, d, l, e, o, tp, "re-adopted");
      UpdatePanel();
   }
}

//+------------------------------------------------------------------+
//| OPEN (market) - target explicit, from the ladder                  |
//+------------------------------------------------------------------+
bool OpenMarket(int dir, double lot, string reason, double target)
{
   lot = NormalizeLot(lot);
   if(lot <= 0) return false;

   ENUM_ORDER_TYPE otype = (dir > 0) ? ORDER_TYPE_BUY : ORDER_TYPE_SELL;
   double price = (dir > 0) ? SymbolInfoDouble(g_symbol, SYMBOL_ASK)
                            : SymbolInfoDouble(g_symbol, SYMBOL_BID);

   double need = 0;
   if(!OrderCalcMargin(otype, g_symbol, lot, price, need))
   { Print("[FRE] OrderCalcMargin failed"); return false; }
   if(need > AccountInfoDouble(ACCOUNT_MARGIN_FREE))
   {
      Print("[FRE] MARGIN SHORT: need ", DoubleToString(need, 2),
            " free ", DoubleToString(AccountInfoDouble(ACCOUNT_MARGIN_FREE), 2));
      if(TimeCurrent() - g_lastMarginAlert >= 300)
      {
         g_lastMarginAlert = TimeCurrent();
         Alert("FirstRedFib: margin short at lot ", DoubleToString(lot, 2));
      }
      return false;
   }

   double tp = (InpServerTP && target > 0) ? target : 0.0;

   bool ok = (dir > 0)
             ? g_trade.Buy (lot, g_symbol, 0.0, 0.0, tp, "FRF " + reason)
             : g_trade.Sell(lot, g_symbol, 0.0, 0.0, tp, "FRF " + reason);
   uint rc = g_trade.ResultRetcode();

   //--- TRADE_RETCODE_PLACED means the SERVER TOOK THE ORDER and the deal is
   //    on its way. It is a success, not a failure. It was missing from this
   //    test, so on a market-execution account the code called a filled order
   //    "failed" and sent a second one.
   //    Live, 2026-08-17 04:00:00 and 04:00:01: two 0.20 BUYs a second apart,
   //    4400.63 and 4401.13, both filled, both ending up with the same T/P.
   bool accepted = (ok && (rc == TRADE_RETCODE_DONE ||
                           rc == TRADE_RETCODE_PLACED ||
                           rc == TRADE_RETCODE_DONE_PARTIAL));

   if(!accepted)
   {
      //--- And even a genuinely bad retcode does not mean nothing happened.
      //    A timeout, a dropped connection or an async fill can hide a real
      //    position. NEVER send a second order without first proving the
      //    book is still empty.
      Sleep(300);
      ulong ct; long cid; int cd; double cl, ce, ctp; datetime co;
      if(FindOurPosition(ct, cid, cd, cl, ce, co, ctp) && cd == dir)
      {
         Print("[FRE] open returned ", rc, " (",
               g_trade.ResultRetcodeDescription(),
               ") but a position of ours IS on the book - not retrying");
         accepted = true;
      }
      else if(tp > 0 && (rc == TRADE_RETCODE_INVALID_STOPS ||
                         rc == TRADE_RETCODE_INVALID_PRICE))
      {
         //--- ONLY these two prove the server rejected the request outright,
         //    so nothing can still be in flight. A TIMEOUT or a dropped
         //    connection must never reach here: the first order may be
         //    filling, and a second send would put two positions on the book.
         Print("[FRE] open rejected for its stops (", rc, ") - retrying "
               "without TP");
         ok = (dir > 0)
              ? g_trade.Buy (lot, g_symbol, 0.0, 0.0, 0.0, "FRF " + reason)
              : g_trade.Sell(lot, g_symbol, 0.0, 0.0, 0.0, "FRF " + reason);
         rc = g_trade.ResultRetcode();
         accepted = (ok && (rc == TRADE_RETCODE_DONE ||
                            rc == TRADE_RETCODE_PLACED ||
                            rc == TRADE_RETCODE_DONE_PARTIAL));
         if(!accepted)
         {
            Sleep(300);
            if(FindOurPosition(ct, cid, cd, cl, ce, co, ctp) && cd == dir)
               accepted = true;
         }
      }
   }

   if(!accepted)
   {
      Print("[FRE] open failed: ", rc, " ", g_trade.ResultRetcodeDescription());
      return false;
   }

   ulong ticket; long id; int pd; double pl, pe, ptp; datetime po;
   if(!FindOurPosition(ticket, id, pd, pl, pe, po, ptp))
   {
      Print("[FRE] open accepted, position not visible yet - adopt next tick");
      return true;
   }

   AdoptPosition(ticket, id, pd, pl, pe, po, 0, "OPEN (" + reason + ")", target);
   g_lastAction = reason + " " + (pd > 0 ? "BUY " : "SELL ") + DoubleToString(pl, 2);
   LogRow("open", pd, pl, pe, target, reason, 0);
   SaveState();
   UpdatePanel();
   return true;
}

//+------------------------------------------------------------------+
//| CLOSE - EMPTY_VALUE means NOT closed (caller must not assume flat)|
//+------------------------------------------------------------------+
double ClosePos(string reason)
{
   if(!g_havePos) return EMPTY_VALUE;
   if(!PositionSelectByTicket(g_posTicket)) return EMPTY_VALUE;  // Sync classifies

   double estimate = PositionGetDouble(POSITION_PROFIT) + PositionGetDouble(POSITION_SWAP);
   double lot      = PositionGetDouble(POSITION_VOLUME);
   double entry    = PositionGetDouble(POSITION_PRICE_OPEN);

   g_closeInFlight = false;

   bool ok = g_trade.PositionClose(g_posTicket);
   uint rc = g_trade.ResultRetcode();

   //--- PLACED means the SERVER TOOK IT. Calling that a failure made the
   //    flip look unfinished while the position was already gone.
   if(!ok || (rc != TRADE_RETCODE_DONE && rc != TRADE_RETCODE_PLACED))
   {
      if(rc == TRADE_RETCODE_DONE_PARTIAL)
      {
         if(PositionSelectByTicket(g_posTicket))
         {
            g_posLot = PositionGetDouble(POSITION_VOLUME);
            Print("[FRE] partial close, remaining ", DoubleToString(g_posLot, 2));
         }
         g_closeInFlight = true;      // accepted, just not finished
         return EMPTY_VALUE;
      }
      //--- A non-DONE retcode is NOT proof the close was rejected. A TIMEOUT,
      //    a requote, a price-off or a dropped connection all mean UNKNOWN -
      //    the server may already have taken it. Reporting a plain failure
      //    made EvalFlip drop the reverse it owed, and the chain then
      //    re-entered through EvalLadder at InpStartLot.
      //    Live 2026.08.17 13:32: SELL 0.10 closed for -57.60, the reverse
      //    should have been BUY 0.20 - what actually opened, two minutes
      //    later, was "ladder BUY 0.10".
      //    Prove the book before calling it a failure.
      Sleep(300);
      if(!PositionSelectByTicket(g_posTicket))
      {
         g_closeInFlight = true;      // off the book: the close DID happen
         Print("[FRE] close reported ", rc, " (",
               g_trade.ResultRetcodeDescription(),
               ") but the position is OFF THE BOOK - treating as CLOSED, "
               "the owed reverse stands");
         return EMPTY_VALUE;
      }
      Print("[FRE] close failed: ", rc, " ", g_trade.ResultRetcodeDescription());
      return EMPTY_VALUE;
   }

   //--- PLACED is not DONE. The server took the request; it can still end in
   //    a rejection. Reporting success here would clear g_havePos on a
   //    position that is still open, and EvalFlip would then put the reverse
   //    on top of it - two positions, the one thing this EA must never do.
   //    Prove the book is empty before saying the close worked.
   if(rc == TRADE_RETCODE_PLACED)
   {
      Sleep(300);
      if(PositionSelectByTicket(g_posTicket))
      {
         g_closeInFlight = true;      // accepted, just not settled
         Print("[FRE] close was PLACED but the position is still on the book "
               "- treating as NOT closed, retrying next bar");
         return EMPTY_VALUE;
      }
   }

   double profit = estimate;
   ulong  deal   = g_trade.ResultDeal();
   if(deal > 0 && HistoryDealSelect(deal))
      profit = HistoryDealGetDouble(deal, DEAL_PROFIT)
             + HistoryDealGetDouble(deal, DEAL_SWAP)
             + HistoryDealGetDouble(deal, DEAL_COMMISSION);

   Print("[FRE] CLOSE ", (g_posDir > 0 ? "BUY " : "SELL "), DoubleToString(lot, 2),
         "  profit ", DoubleToString(profit, 2), "  (", reason, ")");
   LogRow("close", g_posDir, lot, entry, g_posTarget, reason, profit);

   g_havePos = false; g_posTicket = 0; g_posId = 0;
   g_posTarget = 0;   g_noTPAlerted = false;
   SaveState();
   return profit;
}

//+------------------------------------------------------------------+
//| T/P backup check - every tick                                     |
//+------------------------------------------------------------------+
void CheckTP()
{
   if(!g_havePos || g_posTarget <= 0) return;

   bool hit = (g_posDir > 0)
              ? (SymbolInfoDouble(g_symbol, SYMBOL_BID) >= g_posTarget)
              : (SymbolInfoDouble(g_symbol, SYMBOL_ASK) <= g_posTarget);
   if(!hit) return;

   double target = g_posTarget;
   int    dir    = g_posDir;
   double profit = ClosePos("tp");
   if(profit == EMPTY_VALUE)
   {
      //--- accepted but not settled: it IS a win. Book it now, or the rung
      //    never advances and the next M2 candle re-trades the level.
      if(g_closeInFlight)
      {
         g_flipCount = 0;
         g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
         SetRungFromPrice(target);
         SaveState();
      }
      return;
   }

   g_flipCount = 0;                           // a win ends the chain
   g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;   // M1: a win owes nothing
   g_lastAction = (dir > 0 ? "BUY" : "SELL") + StringFormat(" TP %+.2f", profit);
   SetRungFromPrice(target);                  // the win climbs the ladder
   UpdatePanel();
}

//+------------------------------------------------------------------+
//| PENDING LIMIT ORDERS (broker-side retest entries)                 |
//+------------------------------------------------------------------+
bool FindOurOrder(ulong &ticket, int &dir, double &price, double &tp)
{
   for(int i = OrdersTotal() - 1; i >= 0; i--)
   {
      ulong t = OrderGetTicket(i);
      if(t == 0) continue;
      if(OrderGetInteger(ORDER_MAGIC) != InpMagic) continue;
      if(OrderGetString(ORDER_SYMBOL) != g_symbol) continue;

      long type = OrderGetInteger(ORDER_TYPE);
      if(type != ORDER_TYPE_BUY_LIMIT && type != ORDER_TYPE_SELL_LIMIT) continue;

      ticket = t;
      dir    = (type == ORDER_TYPE_BUY_LIMIT) ? 1 : -1;
      price  = OrderGetDouble(ORDER_PRICE_OPEN);
      tp     = OrderGetDouble(ORDER_TP);
      return true;
   }
   return false;
}

//--- returns true when NO pending of ours remains. A false return means an
//    order is mid-fill or the delete was rejected - the caller must NOT
//    proceed to place/open, or two entry paths end up armed at once.
bool CancelPendingOrders(string why)
{
   ulong t; int d; double p, tp;
   int guard = 0;
   while(FindOurOrder(t, d, p, tp) && guard++ < 10)
   {
      if(g_trade.OrderDelete(t))
         Print("[FRE] pending cancelled (", why, ")");
      else
      {
         Print("[FRE] cancel failed (", g_trade.ResultRetcode(),
               ") - order may be filling; retry next bar");
         return false;
      }
   }
   ulong t2; int d2; double p2, tp2;
   return !FindOurOrder(t2, d2, p2, tp2);
}


//+------------------------------------------------------------------+
//| THE STATE MACHINE                                                 |
//|   band   -> InpCandleTF (M30)   ladder -> InpLadderTF (M2)        |
//|   flip   -> InpFlipTF   (M2)                                      |
//+------------------------------------------------------------------+
//--- Read the last CLOSED candle of tf. Returns false when it is not usable
//    as a confirmation: no data, or it is not strictly later than the red
//    source candle (the candle that defines the lines can never confirm).
bool ConfirmCandle(ENUM_TIMEFRAMES tf, double &lo1, double &hi1, string role,
                   datetime notBefore = 0)
{
   datetime cTime = iTime(g_symbol, tf, 1);
   if(cTime <= 0) return false;

   //--- the candle must have CLOSED after the thing it is confirming existed.
   //    A T/P fill sets the new rung mid-candle; that running candle is by
   //    construction on the losing side of the level the T/P just paid at
   //    (a BUY T/P is reached from below), so letting it confirm would sell
   //    every breakout at the exact moment it paid.
   if(notBefore > 0 && cTime + PeriodSeconds(tf) <= notBefore)
   {
      if(InpVerbose)
         Print("[FRE] ", role, " skip: candle ", TimeToString(cTime, TIME_MINUTES),
               " closed before the current state was set");
      return false;
   }

   if(cTime < g_srcTime + PeriodSeconds(InpCandleTF))
   {
      if(InpVerbose)
         Print("[FRE] ", role, " skip: candle ", TimeToString(cTime, TIME_MINUTES),
               " is not past the red source candle yet");
      return false;
   }

   //--- WHOLE candle beyond the level, wick included: up tests the LOW,
   //    down tests the HIGH. A close beyond with a wick back does not count.
   lo1 = iLow (g_symbol, tf, 1);
   hi1 = iHigh(g_symbol, tf, 1);
   if(lo1 <= 0 || hi1 <= 0) return false;

   if(InpVerbose)
      Print("[FRE] ", role, " candle ", TimeToString(cTime, TIME_MINUTES),
            "  L ", DoubleToString(lo1, g_digits),
            " H ", DoubleToString(hi1, g_digits),
            "  band ", DoubleToString(g_lower, g_digits), "-",
            DoubleToString(g_upper, g_digits),
            "  rung ", (g_rungKind == RK_BAND ? "band"
                        : DoubleToString(g_rungPrice, g_digits)),
            "  pos ", (g_havePos ? (g_posDir > 0 ? "BUY" : "SELL") : "flat"));
   return true;
}

//--- position open: M30 close beyond the direction line -> flip x2
void EvalFlip(double lo1, double hi1)
{
   double dline = (g_rungKind == RK_LEVEL) ? g_rungPrice
                 : ((g_posDir > 0) ? g_lower : g_upper);

   //--- whole candle beyond the direction line, wick included
   bool flip = (g_posDir > 0) ? (hi1 < dline - g_eps)   // BUY  -> all below
                              : (lo1 > dline + g_eps);  // SELL -> all above
   if(!flip) return;

   //--- LICENCE EXPIRED: the flip line still gets us OUT, but it does not
   //    open the reverse. The position therefore has two exits left - its
   //    take profit and this line - and once it is gone the EA is idle.
   if(!g_licOK)
   {
      Print("[FRE] licence expired - closing on the flip line, no reverse");
      double pcx = ClosePos("licence-expired");
      if(pcx != EMPTY_VALUE)
      {
         //--- the chain is finished for good: reset it so a same-day licence
         //    renewal does not resume the flip ladder mid-depth, and halt so
         //    the panel says HALTED instead of "waiting M2 confirm, lot 0.10"
         g_flipCount   = 0;
         g_chainHalted = true;
         g_lastAction  = StringFormat("licence close %+.2f", pcx);
         SaveState();
         UpdatePanel();
      }
      return;
   }

   double vol = g_posLot;
   if(PositionSelectByTicket(g_posTicket))
      vol = PositionGetDouble(POSITION_VOLUME);

   //--- flip cap: the chain doubles, so an unbounded chain is unbounded
   //    risk. At the cap the loser is still closed - the reverse is not
   //    opened, and no new entry is armed until the next trading day.
   if(InpMaxFlips > 0 && g_flipCount >= InpMaxFlips)
   {
      Print("[FRE] FLIP CAP ", InpMaxFlips, " reached - closing and halting for today");
      Alert("FirstRedFib: flip cap reached, chain closed, halted until tomorrow");
      double pc = ClosePos("flip-cap");
      if(pc != EMPTY_VALUE)
      {
         g_chainHalted = true;
         g_lastAction  = StringFormat("flip cap - halted %+.2f", pc);
         SaveState();
         UpdatePanel();
      }
      return;
   }

   int    newDir = -g_posDir;

   //--- ARITHMETIC progression: start, start+step, start+2*step, ...
   //    (0.10 -> 0.20 -> 0.30 -> 0.40). Doubling reached 12.80 lots by the
   //    8th flip - $1,280 a point - which is why the chain needed a cap.
   //    Linear growth makes an uncapped chain survivable.
   double newLot = NormalizeLot(InpStartLot + InpLotStep * (g_flipCount + 1));

   if(InpMaxLot > 0 && newLot > InpMaxLot)
   {
      newLot = NormalizeLot(InpMaxLot);
      Print("[FRE] lot ceiling: reverse capped at ", DoubleToString(newLot, 2));
   }

   //--- target from the side the reverse will FILL at, not from the line: a
   //    news candle can close far beyond the next structure, which would put
   //    the T/P behind the reverse's entry and leave it targetless.
   double rpx = MarketPrice(newDir);
   double target = (newDir > 0) ? NextStructUp(MathMax(dline, rpx))
                                : NextStructDown(MathMin(dline, rpx));

   g_pendingDir    = newDir;                    // owe the reverse BEFORE closing
   g_pendingLot    = newLot;
   g_pendingTarget = target;
   SaveState();

   if(ClosePos("flip") == EMPTY_VALUE)
   {
      //--- The owed reverse is NEVER dropped here. It used to be dropped when
      //    PositionSelectByTicket still returned the position - but the
      //    terminal's position cache lags the server, and a TIMEOUT / requote
      //    / price-off retcode means UNKNOWN, not rejected. Every time that
      //    guard fired on a close that had actually executed, the flip was
      //    lost: OnPositionGone then saw no owed reverse, wiped g_flipCount,
      //    and the next M2 candle re-entered through EvalLadder at
      //    InpStartLot. That is the 0.10-instead-of-0.20 bug.
      //
      //    Keeping it owed is safe in BOTH outcomes:
      //      close DID execute -> SyncPosition clears g_havePos and
      //                           RetryPendingFlip opens the reverse at once
      //      close did NOT     -> RetryPendingFlip is gated on !g_havePos, so
      //                           the reverse cannot fire on top of the loser;
      //                           the next flip candle simply retries the close
      //    A win (CheckTP / OnPositionGone tpFill) and a day rollover both
      //    clear a stale owed reverse, so it can never outlive its chain.
      Print("[FRE] flip close did not confirm (in-flight=", g_closeInFlight,
            ") - owed reverse ", (g_pendingDir > 0 ? "BUY " : "SELL "),
            DoubleToString(g_pendingLot, 2), " STANDS");
      return;
   }

   if(OpenMarket(newDir, newLot, "flip", target))
   {
      //--- PLACED means accepted, NOT filled. Until the position is really on
      //    the book, leave the reverse owed: SyncPosition consumes it when it
      //    adopts, and if the deal is rejected RetryPendingFlip re-sends it.
      if(!g_havePos) return;
      g_flipCount++;
      Print("[FRE] flip ", g_flipCount,
            (InpMaxFlips > 0 ? "/" + IntegerToString(InpMaxFlips) : ""),
            "  lot ", DoubleToString(newLot, 2));
      g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
      SaveState();
   }
   // open failed -> owed flip retried from OnTick
}

//--- BAND state (rung 0). Confirmed on the source timeframe (M30, the red
//    candle) - the deliberate wait. Opens AT MARKET, no pending order.
void EvalBand(double lo1, double hi1)
{
   if(!g_licOK) return;               // licence expired - no new chain
   if(g_chainHalted) return;          // flip cap hit - nothing new until tomorrow

   {
      if(lo1 > g_upper + g_eps)       // whole candle above the band
      {
         //--- The order opens AT MARKET, so the rung and the target must be
         //    measured from the price it will fill at - NOT from the candle's
         //    low. A candle whose low sits just under a level but which then
         //    ran far past it would otherwise walk nothing and target a level
         //    BELOW the fill: the broker rejects that T/P, the retry opens
         //    naked, and the result is a position with no target at all.
         double px = MarketPrice(1);
         double R = g_upper;
         int guard = 0;
         while(guard++ < MAX_LEV)
         {
            double nxt = NextStructUp(R);
            if(nxt <= 0 || nxt >= px - g_eps) break;   // cleared BY PRICE
            R = nxt;
         }
         if(R > g_upper) SetRungFromPrice(R);
         OpenMarket(1, InpStartLot, "band", NextStructUp(MathMax(R, px)));
      }
      else if(hi1 < g_lower - g_eps)  // whole candle below the band
      {
         double px = MarketPrice(-1);
         double R = g_lower;
         int guard = 0;
         while(guard++ < MAX_LEV)
         {
            double nxt = NextStructDown(R);
            if(nxt <= 0 || nxt <= px + g_eps) break;
            R = nxt;
         }
         if(R < g_lower) SetRungFromPrice(R);
         OpenMarket(-1, InpStartLot, "band", NextStructDown(MathMin(R, px)));
      }
      // inside the band: nothing
      return;
   }
}

//--- LADDER state (rung is a level). Confirmed on the fast timeframe and
//    opened AT MARKET where the confirmation happened - no retest limit.
void EvalLadder(double lo1, double hi1)
{
   if(!g_licOK) return;               // licence expired - no new chain
   if(g_chainHalted || g_rungKind != RK_LEVEL) return;

   double R = g_rungPrice;
   int guard = 0;

   if(lo1 > R + g_eps)                          // whole candle above the rung
   {
      //--- every target below is taken from MathMax(level, px): the order
      //    fills at the market, so a target derived only from the candle can
      //    land BEHIND the fill when the candle ran after its low. The broker
      //    then rejects the T/P and the retry opens the position naked.
      double px = MarketPrice(1);
      while(guard++ < MAX_LEV)
      {
         double nxt = NextStructUp(R);
         if(nxt <= 0) break;

         if(nxt == g_lower && R < g_lower)      // next structure up is the band
         {
            if(lo1 < g_lower - g_eps) break;    // candle never REACHED the band:
                                                // keep the rung, retest limit below
            if(lo1 > g_upper + g_eps)           // confirmed through the band
            {
               SetRungBand();
               OpenMarket(1, InpStartLot, "band",
                          NextStructUp(MathMax(g_upper, px)));
               return;
            }
            SetRungBand();
            return;                             // parked inside the band
         }
         if(lo1 > nxt + g_eps) { R = nxt; continue; }
         break;
      }
      SetRungFromPrice(R);
      if(g_rungKind == RK_LEVEL)
         OpenMarket(1, InpStartLot, "ladder", NextStructUp(MathMax(R, px)));
      return;
   }

   if(hi1 < R - g_eps)                          // whole candle below the rung
   {
      double px = MarketPrice(-1);
      while(guard++ < MAX_LEV)
      {
         double nxt = NextStructDown(R);
         if(nxt <= 0) break;

         if(nxt == g_upper && R > g_upper)      // next structure down is the band
         {
            if(hi1 > g_upper + g_eps) break;    // candle never REACHED the band:
                                                // keep the rung
            if(hi1 < g_lower - g_eps)
            {
               SetRungBand();
               OpenMarket(-1, InpStartLot, "band",
                          NextStructDown(MathMin(g_lower, px)));
               return;
            }
            SetRungBand();
            return;                             // parked inside the band
         }
         if(hi1 < nxt - g_eps) { R = nxt; continue; }
         break;
      }
      SetRungFromPrice(R);
      if(g_rungKind == RK_LEVEL)
         OpenMarket(-1, InpStartLot, "ladder", NextStructDown(MathMin(R, px)));
      return;
   }
   // candle straddles the rung: no confirmation, leave things as they are
}

//--- owed flip retry (throttled)
void RetryPendingFlip()
{
   if(g_havePos || g_pendingDir == 0) return;

   //--- licence expired between the close and the reverse: drop the reverse,
   //    the close already did its job
   if(!g_licOK)
   {
      Print("[FRE] licence expired - owed reverse dropped, EA is now idle");
      g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
      SaveState();
      return;
   }

   //--- an owed flip belongs to its own trading day only
   if(g_dayStart == 0 || DayStartFor(TimeCurrent()) != g_dayStart) return;

   //--- The reverse must land the moment the loser is off the book: "close and
   //    open immediately" is the whole point of the flip, and the spec has no
   //    stop loss behind it. 60s between attempts meant a rejected first send
   //    left the account flat through a full minute of the move it had just
   //    been stopped out by. The FIRST attempt is unthrottled either way
   //    (g_lastPendingTry is 0 until one is made).
   if(TimeCurrent() - g_lastPendingTry < 5) return;
   g_lastPendingTry = TimeCurrent();

   Print("[FRE] retrying owed flip ", (g_pendingDir > 0 ? "BUY " : "SELL "),
         DoubleToString(g_pendingLot, 2));
   if(OpenMarket(g_pendingDir, g_pendingLot, "flip-retry", g_pendingTarget))
   {
      if(!g_havePos) return;        // accepted, not on the book yet - keep owing
      g_flipCount++;          // a reverse opened here is still a flip; without
                              // this the next one repeats the same lot
      Print("[FRE] flip ", g_flipCount, " (via retry)  lot ",
            DoubleToString(g_pendingLot, 2));
      g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0; SaveState();
   }
}

//+------------------------------------------------------------------+
//| STATE FILE                                                        |
//+------------------------------------------------------------------+
void SaveState()
{
   int h = FileOpen(g_stateFile, FILE_WRITE | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE) { Print("[FRE] STATE SAVE FAILED err=", GetLastError()); return; }

   FileWriteString(h, "frf_v4\n");
   FileWriteString(h, IntegerToString(g_flipCount) + "\n");
   FileWriteString(h, IntegerToString(g_chainHalted ? 1 : 0) + "\n");
   FileWriteString(h, IntegerToString((long)g_dayStart) + "\n");
   FileWriteString(h, IntegerToString(g_rungKind) + "\n");
   FileWriteString(h, DoubleToString(g_rungPrice, g_digits) + "\n");
   FileWriteString(h, IntegerToString(g_pendingDir) + "\n");
   FileWriteString(h, DoubleToString(g_pendingLot, 2) + "\n");
   FileWriteString(h, DoubleToString(g_pendingTarget, g_digits) + "\n");
   FileWriteString(h, IntegerToString(g_posId) + "\n");
   FileWriteString(h, IntegerToString(g_posDir) + "\n");
   FileWriteString(h, DoubleToString(g_posTarget, g_digits) + "\n");
   FileClose(h);
}

void LoadState()
{
   if(!FileIsExist(g_stateFile)) return;
   int h = FileOpen(g_stateFile, FILE_READ | FILE_TXT | FILE_ANSI);
   if(h == INVALID_HANDLE) { Print("[FRE] STATE LOAD FAILED err=", GetLastError()); return; }

   string tag = FileReadString(h);
   StringTrimRight(tag); StringTrimLeft(tag);
   if(tag != "frf_v4") { FileClose(h); return; }

   int      savedFlips = (int)StringToInteger(FileReadString(h));
   bool     savedHalt  = (StringToInteger(FileReadString(h)) == 1);
   datetime savedDay   = (datetime)StringToInteger(FileReadString(h));
   int      rk         = (int)StringToInteger(FileReadString(h));
   double   rp         = StringToDouble(FileReadString(h));
   int      pDir       = (int)StringToInteger(FileReadString(h));
   double   pLot       = StringToDouble(FileReadString(h));
   double   pTgt       = StringToDouble(FileReadString(h));
   long     savedPosId = StringToInteger(FileReadString(h));
   int      savedPosDir= (int)StringToInteger(FileReadString(h));
   double   savedPosTgt= StringToDouble(FileReadString(h));
   FileClose(h);

   //--- keep the live position's target: if it is still open and carries no
   //    server-side TP, this is the only record of where it was going
   if(savedPosId > 0 && savedPosTgt > 0)
   { g_savedPosIdLive = savedPosId; g_savedPosTgtLive = savedPosTgt; }

   datetime today = DayStartFor(TimeCurrent());
   if(today == 0)
   {
      g_savedDay = savedDay; g_savedRungKind = rk; g_savedRungPrice = rp;
      g_savedPendDir = pDir; g_savedPendLot = pLot; g_savedPendTgt = pTgt;
      g_savedFlips = savedFlips; g_savedHalt = savedHalt;
      Print("[FRE] state stashed until D1 history is ready (incl. owed flip)");
   }
   else if(savedDay == today)
   {
      g_dayStart = savedDay;                   // CRITICAL: without this the
                                               // day-rollover branch fires on a
                                               // same-day restart and wipes the
                                               // rung, pendings and owed flip
      g_rungKind = rk; g_rungPrice = rp;
      g_flipCount = savedFlips;                // chain depth survives a restart
      g_chainHalted = savedHalt;
      g_overnightChecked = true;               // same day: already handled
      if(pDir != 0 && pLot > 0)
      {
         g_pendingDir = pDir; g_pendingLot = pLot; g_pendingTarget = pTgt;
         Print("[FRE] owed flip restored: ", (pDir > 0 ? "BUY " : "SELL "),
               DoubleToString(pLot, 2));
      }
      Print("[FRE] state: same day, rung ",
            (rk == RK_BAND ? "BAND" : DoubleToString(rp, g_digits)));
   }

   //--- position recorded but gone now: if its server TP filled TODAY,
   //    the rung must advance or the ladder logic re-trades the level
   if(savedPosId > 0 && today != 0)
   {
      ulong t; long id; int d; double l, e, tp; datetime o;
      bool still = FindOurPosition(t, id, d, l, e, o, tp) && (id == savedPosId);

      if(!still && HistorySelectByPosition(savedPosId))
      {
         int n = HistoryDealsTotal();
         for(int i = 0; i < n; i++)
         {
            ulong dl = HistoryDealGetTicket(i);
            if(dl == 0) continue;
            long en = HistoryDealGetInteger(dl, DEAL_ENTRY);
            if(en != DEAL_ENTRY_OUT && en != DEAL_ENTRY_OUT_BY) continue;
            if(HistoryDealGetInteger(dl, DEAL_REASON) != DEAL_REASON_TP) continue;

            datetime dealDay = DayStartFor((datetime)HistoryDealGetInteger(dl, DEAL_TIME));
            if(dealDay != 0 && dealDay == today && savedPosTgt > 0)
            {
               Print("[FRE] offline server-TP fill - rung advanced to ",
                     DoubleToString(savedPosTgt, g_digits));
               g_rungKind = RK_LEVEL; g_rungPrice = savedPosTgt;
               g_rungTime = TimeCurrent();   // no pre-restart candle may confirm it
               //--- it is a WIN: the chain is over and whatever it owed is
               //    cancelled. Without this the lot resumed at the old depth,
               //    and a pending saved just before the reboot fired as a
               //    blind market order on the first tick after restart.
               g_flipCount  = 0;
               g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
               g_savedPendDir = 0; g_savedPendLot = 0; g_savedPendTgt = 0;
               LogRow("close", savedPosDir, 0, 0, savedPosTgt, "tp_server_offline",
                      HistoryDealGetDouble(dl, DEAL_PROFIT));
            }
            break;
         }
      }
   }
}

//+------------------------------------------------------------------+
//| CSV                                                               |
//+------------------------------------------------------------------+
void EnsureLogHeader()
{
   if(!InpLogTrades || FileIsExist(g_tradeFile)) return;
   int h = FileOpen(g_tradeFile, FILE_WRITE | FILE_CSV | FILE_ANSI, ',');
   if(h == INVALID_HANDLE) { Print("[FRE] LOG HEADER FAILED err=", GetLastError()); return; }
   FileWrite(h, "time", "event", "dir", "lot", "price", "target", "reason",
                "profit", "upper", "lower", "rung", "equity");
   FileClose(h);
}

void LogRow(string ev, int dir, double lot, double price, double target,
            string reason, double profit)
{
   if(!InpLogTrades) return;
   int h = FileOpen(g_tradeFile, FILE_READ | FILE_WRITE | FILE_CSV | FILE_ANSI, ',');
   if(h == INVALID_HANDLE)
   { Print("[FRE] LOG ROW LOST err=", GetLastError(), " (file open in Excel?)"); return; }
   FileSeek(h, 0, SEEK_END);

   FileWrite(h,
      TimeToString(TimeCurrent(), TIME_DATE | TIME_SECONDS),
      ev, (dir > 0 ? "BUY" : "SELL"), DoubleToString(lot, 2),
      DoubleToString(price, g_digits),
      (target > 0 ? DoubleToString(target, g_digits) : "none"),
      reason, DoubleToString(profit, 2),
      DoubleToString(g_upper, g_digits), DoubleToString(g_lower, g_digits),
      (g_rungKind == RK_BAND ? "band" : DoubleToString(g_rungPrice, g_digits)),
      DoubleToString(AccountInfoDouble(ACCOUNT_EQUITY), 2));
   FileClose(h);
}

//+------------------------------------------------------------------+
//| DRAWING                                                           |
//+------------------------------------------------------------------+
//--- A bar that is certainly ON SCREEN, two in from the right edge. Text
//    parked past the last bar lands in the right-hand margin, which is empty
//    only when chart shift is on - otherwise it is simply invisible.
datetime LabelTime()
{
   int first = (int)ChartGetInteger(0, CHART_FIRST_VISIBLE_BAR);
   int vis   = (int)ChartGetInteger(0, CHART_VISIBLE_BARS);
   int bar   = first - vis + 2;
   if(bar < 0 || vis <= 0) bar = 0;
   datetime t = iTime(_Symbol, _Period, bar);
   if(t <= 0) t = TimeCurrent();
   return t;
}

//--- a horizontal line plus its own caption. OBJ_HLINE spans the whole chart
//    whatever the time anchor, so a level can never be drawn off-screen.
void DrawTaggedLine(string name, double price, string caption, color clr,
                    ENUM_LINE_STYLE style, int width)
{
   if(ObjectFind(0, name) < 0) ObjectCreate(0, name, OBJ_HLINE, 0, 0, price);
   ObjectMove(0, name, 0, 0, price);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
   ObjectSetInteger(0, name, OBJPROP_STYLE, style);
   ObjectSetInteger(0, name, OBJPROP_WIDTH, width);
   ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, name, OBJPROP_BACK, true);
   ObjectSetString (0, name, OBJPROP_TEXT, caption);   // shows on hover too

   string tn = name + "T";
   if(ObjectFind(0, tn) < 0) ObjectCreate(0, tn, OBJ_TEXT, 0, LabelTime(), price);
   ObjectMove(0, tn, 0, LabelTime(), price);
   ObjectSetString (0, tn, OBJPROP_TEXT, caption + " ");
   ObjectSetString (0, tn, OBJPROP_FONT, "Consolas");
   ObjectSetInteger(0, tn, OBJPROP_FONTSIZE, InpPanelFont + 1);
   ObjectSetInteger(0, tn, OBJPROP_COLOR, clr);
   ObjectSetInteger(0, tn, OBJPROP_ANCHOR, ANCHOR_RIGHT_LOWER);  // runs LEFT
   ObjectSetInteger(0, tn, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, tn, OBJPROP_BACK, false);
}

void DrawLines()
{
   ObjectsDeleteAll(0, g_pfx);
   if(!g_haveLines) { ChartRedraw(); return; }

   DrawTaggedLine(g_pfx + "up", g_upper,
                  "0.50  " + DoubleToString(g_upper, g_digits) + "  red " +
                  TimeToString(g_srcTime, TIME_DATE | TIME_MINUTES),
                  clrSilver, STYLE_SOLID, 1);
   DrawTaggedLine(g_pfx + "dn", g_lower,
                  "0.44  " + DoubleToString(g_lower, g_digits),
                  clrSilver, STYLE_SOLID, 1);
   ChartRedraw();
}

//--- Belt and braces for the same problem: if the drawings are gone for ANY
//    reason - a chart rebuild, a template load, the user deleting them - put
//    them straight back. The EA's own numbers are the source of truth, so
//    this can be checked cheaply and often.
void EnsureDrawn()
{
   if(!g_haveLines) return;

   bool bandGone = (ObjectFind(0, g_pfx + "up") < 0 ||
                    ObjectFind(0, g_pfx + "dn") < 0);
   bool levGone  = g_ladderReady &&
                   ((g_upCount > 0 && ObjectFind(0, g_pfx + "L0") < 0) ||
                    (g_dnCount > 0 && ObjectFind(0, g_pfx + "D0") < 0));

   if(bandGone) { DrawLines(); levGone = true; }   // DrawLines clears the prefix
   if(levGone && g_ladderReady) DrawLevels();
}

//--- every caption is anchored to a bar, so it scrolls away as time passes
//    and when the user pans. Walk them all back to the right edge whenever
//    the panel refreshes.
void RefreshLevelLabels()
{
   datetime at = LabelTime();
   string names[2 + 2 * LABEL_SLOTS];
   int n = 0;
   names[n++] = g_pfx + "upT";
   names[n++] = g_pfx + "dnT";
   for(int i = 0; i < LABEL_SLOTS; i++)
   {
      names[n++] = g_pfx + "L" + IntegerToString(i) + "T";
      names[n++] = g_pfx + "D" + IntegerToString(i) + "T";
   }
   for(int i = 0; i < n; i++)
      if(ObjectFind(0, names[i]) >= 0)
         ObjectMove(0, names[i], 0, at,
                    ObjectGetDouble(0, names[i], OBJPROP_PRICE));
}

//--- the day a level came from, for the panel. 0 = not one of ours.
datetime DayOfLevel(double p)
{
   for(int i = 0; i < g_upCount; i++)
      if(MathAbs(g_upLev[i] - p) <= g_eps) return g_upDay[i];
   for(int i = 0; i < g_dnCount; i++)
      if(MathAbs(g_dnLev[i] - p) <= g_eps) return g_dnDay[i];
   return 0;
}

void DrawLevels()
{
   for(int i = 0; i < 10; i++)
   {
      ObjectDelete(0, g_pfx + "L" + IntegerToString(i));
      ObjectDelete(0, g_pfx + "L" + IntegerToString(i) + "T");
      ObjectDelete(0, g_pfx + "D" + IntegerToString(i));
      ObjectDelete(0, g_pfx + "D" + IntegerToString(i) + "T");
   }

   for(int i = 0; i < g_upCount && i < 5; i++)
      DrawTaggedLine(g_pfx + "L" + IntegerToString(i), g_upLev[i],
                     TimeToString(g_upDay[i], TIME_DATE) + "  HIGH  " +
                     DoubleToString(g_upLev[i], g_digits),
                     clrGoldenrod, STYLE_DOT, 1);
   for(int i = 0; i < g_dnCount && i < 5; i++)
      DrawTaggedLine(g_pfx + "D" + IntegerToString(i), g_dnLev[i],
                     TimeToString(g_dnDay[i], TIME_DATE) + "  LOW   " +
                     DoubleToString(g_dnLev[i], g_digits),
                     clrSteelBlue, STYLE_DOT, 1);
   ChartRedraw();
}

//+------------------------------------------------------------------+
//| PANEL                                                             |
//+------------------------------------------------------------------+
void PanelRow(int idx, string text, color clr)
{
   string name = g_ppfx + IntegerToString(idx);
   if(ObjectFind(0, name) < 0)
   {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_ANCHOR, ANCHOR_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetString (0, name, OBJPROP_FONT, "Consolas");
   }
   ObjectSetInteger(0, name, OBJPROP_XDISTANCE, 14);
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, 24 + idx * (InpPanelFont + 6));
   ObjectSetInteger(0, name, OBJPROP_FONTSIZE, InpPanelFont);
   ObjectSetInteger(0, name, OBJPROP_COLOR, clr);
   ObjectSetString (0, name, OBJPROP_TEXT, text);
}

string Row(string l, string v)
{
   string s = l;
   while(StringLen(s) < 9) s += " ";
   return s + v;
}

void UpdatePanel()
{
   if(!InpShowPanel) return;

   string bg = g_ppfx + "BG";
   if(ObjectFind(0, bg) < 0)
   {
      ObjectCreate(0, bg, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, bg, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, bg, OBJPROP_XDISTANCE, 8);
      ObjectSetInteger(0, bg, OBJPROP_YDISTANCE, 18);
      ObjectSetInteger(0, bg, OBJPROP_BGCOLOR, C'18,18,26');
      ObjectSetInteger(0, bg, OBJPROP_BORDER_COLOR, clrDimGray);
      ObjectSetInteger(0, bg, OBJPROP_BORDER_TYPE, BORDER_FLAT);
      ObjectSetInteger(0, bg, OBJPROP_SELECTABLE, false);
   }
   ObjectSetInteger(0, bg, OBJPROP_XSIZE, InpPanelFont * 28);
   ObjectSetInteger(0, bg, OBJPROP_YSIZE, 12 * (InpPanelFont + 6) + 14);

   int r = 0;
   PanelRow(r++, "Bot4Algo  XAUUSD   v" + EA_VER, clrWhite);

   if(g_haveLines)
   {
      PanelRow(r++, Row("UPPER", DoubleToString(g_upper, g_digits)), clrYellow);
      PanelRow(r++, Row("LOWER", DoubleToString(g_lower, g_digits)), clrYellow);
      PanelRow(r++, Row("rung", g_rungKind == RK_BAND ? "band"
                        : DoubleToString(g_rungPrice, g_digits)), clrWhite);

      double basis = (g_rungKind == RK_LEVEL) ? g_rungPrice : g_upper;
      double nu = NextStructUp(basis);
      double bd = (g_rungKind == RK_LEVEL) ? g_rungPrice : g_lower;
      double nd = NextStructDown(bd);
      datetime du = DayOfLevel(nu), dd = DayOfLevel(nd);
      PanelRow(r++, Row("next up", nu > 0
                        ? DoubleToString(nu, g_digits) +
                          (du > 0 ? "  H " + TimeToString(du, TIME_DATE) : "  band")
                        : "none"), clrLime);
      PanelRow(r++, Row("next dn", nd > 0
                        ? DoubleToString(nd, g_digits) +
                          (dd > 0 ? "  L " + TimeToString(dd, TIME_DATE) : "  band")
                        : "none"), clrTomato);
   }
   else
   {
      PanelRow(r++, Row("lines", "waiting for red candle"), clrOrange);
      for(int i = 0; i < 4; i++) PanelRow(r++, "", clrWhite);
   }

   if(g_havePos)
   {
      PanelRow(r++, Row("pos", (g_posDir > 0 ? "BUY " : "SELL ") +
                        DoubleToString(g_posLot, 2) + " @ " +
                        DoubleToString(g_posEntry, g_digits) +
                        (g_flipCount > 0 ? "  f" + IntegerToString(g_flipCount) +
                        (InpMaxFlips > 0 ? "/" + IntegerToString(InpMaxFlips) : "") : "")),
               g_posDir > 0 ? clrLime : clrTomato);
      datetime dt = DayOfLevel(g_posTarget);
      PanelRow(r++, Row("target", g_posTarget > 0
                        ? DoubleToString(g_posTarget, g_digits) +
                          (dt > 0 ? (g_posDir > 0 ? "  H " : "  L ") +
                                    TimeToString(dt, TIME_DATE) : "  band")
                        : "NONE (flip only)"),
               g_posTarget > 0 ? clrAqua : clrOrange);
   }
   else if(g_chainHalted)
   {
      PanelRow(r++, Row("pos", "HALTED - flip cap"), clrRed);
      PanelRow(r++, Row("resume", "next trading day"), clrOrange);
   }
   else if(g_pendingDir != 0)
   {
      PanelRow(r++, Row("pos", "flat - OWED FLIP"), clrOrange);
      PanelRow(r++, Row("owed", (g_pendingDir > 0 ? "BUY " : "SELL ") +
                        DoubleToString(g_pendingLot, 2)), clrOrange);
   }
   else
   {
      PanelRow(r++, Row("pos", "flat"), clrGray);
      PanelRow(r++, Row("waiting", (g_rungKind == RK_BAND
                        ? EnumToString(InpCandleTF) : EnumToString(InpLadderTF)) +
                        " confirm,  lot " + DoubleToString(InpStartLot, 2)), clrSilver);
   }

   PanelRow(r++, Row("last", g_lastAction), clrSilver);
   PanelRow(r++, g_licOK ? "" : "LICENCE EXPIRED - exits only, no new trades",
            g_licOK ? clrWhite : clrRed);
   EnsureDrawn();
   RefreshLevelLabels();
   ChartRedraw();
}

//+------------------------------------------------------------------+
//| INIT / DEINIT / TICK                                              |
//+------------------------------------------------------------------+
int OnInit()
{
   g_symbol = _Symbol;
   g_digits = (int)SymbolInfoInteger(g_symbol, SYMBOL_DIGITS);
   g_eps    = SymbolInfoDouble(g_symbol, SYMBOL_POINT) * 3;

   //--- Wrong account: refuse to load - UNLESS one of our positions is already
   //    open. This system has no stop loss; the flip is its only loss exit, so
   //    an EA that walks away from a live position leaves it running with
   //    nothing watching it. A broker moving the client to a new login, or the
   //    client opening a second account, re-inits every EA on the terminal and
   //    would otherwise strand a 0.40 lot with no exit at all.
   //    Wind-down opens NOTHING - every entry path is gated on g_licOK - so it
   //    cannot be abused to keep using an unlicensed build.
   if(!ValidateLicence())
   {
      ulong lt; long lid; int ld; double ll, le, ltp; datetime lo;
      if(!FindOurPosition(lt, lid, ld, ll, le, lo, ltp)) return INIT_FAILED;
      g_licOK = false;
      Print("[FRE] unlicensed account, but one of our positions is open - "
            "loading in WIND-DOWN mode: exits only, no new trades");
      Alert("FirstRedFib: unlicensed account. An open position is being wound "
            "down (exits only). No new trades will be opened.");
   }

   if(StringFind(g_symbol, "XAU") < 0)
   {
      //--- the ladder scale now follows the symbol, but the MONEY does not
      double px = SymbolInfoDouble(g_symbol, SYMBOL_BID);
      double tv = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_VALUE);
      double ts = SymbolInfoDouble(g_symbol, SYMBOL_TRADE_TICK_SIZE);
      double perPoint = (ts > 0) ? InpStartLot * tv / ts : 0;
      Print("[FRE] NOT XAUUSD - running on ", g_symbol, " at ",
            DoubleToString(px, g_digits), ". The ladder gap scales itself, but ",
            DoubleToString(InpStartLot, 2), " lot here is ",
            DoubleToString(perPoint, 2),
            " per 1.00 price point - check the lot before you leave it running.");
   }

   //--- a level closer to the band than the band is wide would snap the rung
   //    back to BAND the moment it is set, and the flip line with it
   if(InpMinLevelGap != 0 && InpMinLevelGap < 0.1)
   {
      Print("[FRE] InpMinLevelGap ", DoubleToString(InpMinLevelGap, 2),
            " is too small - levels must stay clear of the band. Use >= 0.1");
      return INIT_PARAMETERS_INCORRECT;
   }

   g_trade.SetExpertMagicNumber((ulong)InpMagic);
   g_trade.SetDeviationInPoints(30);

   g_stateFile = "FRF_State_"  + g_symbol + ".txt";
   g_tradeFile = "FRF_Trades_" + g_symbol + ".csv";
   EnsureLogHeader();

   g_dayStart = 0;                 // LoadState/UpdateLines will set it
   LoadState();
   //--- M1: if a position is on the book, any owed reverse belongs to a flip
   //    that never completed and must not fire on top of it
   {
      ulong pt; long pid; int pdr; double plt, pen, ptpx; datetime pop;
      if(FindOurPosition(pt, pid, pdr, plt, pen, pop, ptpx) && g_pendingDir != 0)
      {
         Print("[FRE] a position is open, so the restored owed reverse is "
               "dropped - it belonged to a flip that never finished");
         g_pendingDir = 0; g_pendingLot = 0; g_pendingTarget = 0;
      }
   }

   //--- v2.40 places no pending orders. A limit left on the book by an
   //    earlier build carries the same magic, so FindOurOrder would adopt it
   //    if it filled - a trade this version never intended, at a stale price
   //    and a stale lot. Nothing else cancels one while the EA is flat.
   CancelPendingOrders("v2.4 uses market orders only");

   //--- adopt an open position BEFORE the first UpdateLines call, so the
   //    overnight continue/close decision sees it (a warm restart across
   //    midnight would otherwise skip the decision entirely)
   ulong ticket; long id; int dir; double lot, entry, tp; datetime opened;
   if(FindOurPosition(ticket, id, dir, lot, entry, opened, tp))
   {
      AdoptPosition(ticket, id, dir, lot, entry, opened, tp, "adopted",
                    (id == g_savedPosIdLive) ? g_savedPosTgtLive : 0);
      g_lastAction = "adopted after restart";
   }

   //--- neither marker may point at a candle that closed before the EA was
   //    watching: seed both with the bar that is running right now
   g_lastLadder = iTime(g_symbol, InpLadderTF, 0);
   g_lastFlip   = iTime(g_symbol, InpFlipTF,   0);
   if(g_rungTime == 0) g_rungTime = TimeCurrent();

   UpdateLines();

   Print("[FRE] BUILD v", EA_VER, "  magic ", InpMagic);
   Print("[FRE] v2 ready.  band ", EnumToString(InpCandleTF),
         " | ladder ", EnumToString(InpLadderTF),
         " | flip ", EnumToString(InpFlipTF),
         "   market entries only (no limits)");
   Print("[FRE] start lot ", DoubleToString(InpStartLot, 2),
         "  +", DoubleToString(InpLotStep, 2), "/flip",
         "  flip cap ", (InpMaxFlips > 0 ? IntegerToString(InpMaxFlips) : "NONE"),
         "  ladder ", InpMaxTPDaysBack, "d gap ",
         (InpMinLevelGap > 0 ? DoubleToString(InpMinLevelGap, 2) : "AUTO"),
         "  ALL decisions on ", EnumToString(InpCandleTF), " close  (no stop loss)");
   if(InpMaxFlips <= 0)
      Print("[FRE] flip cap disabled - lot grows linearly (+",
            DoubleToString(InpLotStep, 2), " per flip), so the chain is bounded");
   UpdatePanel();
   return INIT_SUCCEEDED;
}

//--- scroll or zoom moves the visible window, so the captions have to follow
//    it or they end up off-screen again
void OnChartEvent(const int id, const long &lparam, const double &dparam,
                  const string &sparam)
{
   //--- fires after a timeframe switch, a scroll, a zoom and a template load
   if(id == CHARTEVENT_CHART_CHANGE)
   { EnsureDrawn(); RefreshLevelLabels(); ChartRedraw(); }
}

void OnDeinit(const int reason)
{
   SaveState();
   //--- A timeframe switch, an input change and a recompile all re-init the EA
   //    on the SAME chart. Clearing the drawings there loses them for the rest
   //    of the day: MT5 is still rebuilding the chart while OnInit redraws, so
   //    the new objects are dropped, and DrawLines only runs again when the
   //    lines themselves change - tomorrow.
   //    Written as an EXCLUSION list, not a list of exits: a whitelist missed
   //    REASON_INITFAILED, so an EA that refused to load left a complete
   //    live-looking panel behind - "pos BUY 0.40 f3", "last flip 3" - on a
   //    chart where nothing was watching the position any more.
   if(reason != REASON_CHARTCHANGE && reason != REASON_PARAMETERS &&
      reason != REASON_RECOMPILE)
   {
      ObjectsDeleteAll(0, g_pfx);
      ObjectsDeleteAll(0, g_ppfx);
   }
   ChartRedraw();
}

void OnTick()
{
   SyncPosition();                 // orphans / vanished / partials

   //--- The fast markers must advance on EVERY tick, whatever branch runs.
   //    Updating them only inside their own branch froze them for the whole
   //    life of a position, so the first tick after a T/P compared a live M2
   //    bar time against a marker minutes old, "found a new bar", and
   //    evaluated the candle that was running BEFORE the T/P filled - a
   //    candle that is always on the losing side of the level just paid at.
   //    That opened a counter-trade after every single win.
   datetime tLad = iTime(g_symbol, InpLadderTF, 0);
   datetime tFlp = iTime(g_symbol, InpFlipTF,   0);
   bool newLadder = (tLad > 0 && tLad != g_lastLadder);
   bool newFlip   = (tFlp > 0 && tFlp != g_lastFlip);
   if(tLad > 0) g_lastLadder = tLad;
   if(tFlp > 0) g_lastFlip   = tFlp;

   datetime m30 = iTime(g_symbol, InpCandleTF, 0);
   bool newBar = (m30 > 0 && m30 != g_lastM30);   // 0 = history
                                                  // rebuilding, not a bar
   if(newBar) RecheckLicence();    // an expiry that arrives mid-session is
                                   // caught at the next bar, not at the next
                                   // restart
   if(newBar || !g_haveLines || !g_ladderReady || !g_overnightChecked)
   {
      g_lastM30 = m30;
      UpdateLines();               // day rollover runs BEFORE any flip retry,
                                   // so yesterday's owed flip cannot open today
      if(g_haveLines && !g_ladderReady) BuildLadder();
      EnsureDrawn();               // cheap, and it covers every way a chart
                                   // rebuild can swallow the drawings
   }

   RetryPendingFlip();             // owed reverse (same-day only)
   CheckTP();                      // code backup for the server TP

   if(!g_haveLines || !g_ladderReady) { if(newBar) UpdatePanel(); return; }

   double lo1, hi1;

   //--- FLIP: position open. The confirming candle must have closed AFTER the
   //    position opened, or the bar that was running at entry decides it.
   if(g_havePos)
   {
      if(newFlip && ConfirmCandle(InpFlipTF, lo1, hi1, "flip", g_posOpenTime))
      { EvalFlip(lo1, hi1); UpdatePanel(); }
      return;
   }

   if(g_pendingDir != 0) return;   // owed flip takes precedence over entries

   //--- ENTRY: band uses the slow source timeframe (M30, the red candle),
   //    the ladder the fast one (M2). Both open at market on confirmation.
   if(g_rungKind == RK_BAND)
   {
      if(newBar && ConfirmCandle(InpCandleTF, lo1, hi1, "band"))
      { EvalBand(lo1, hi1); UpdatePanel(); }
   }
   else
   {
      if(newLadder && ConfirmCandle(InpLadderTF, lo1, hi1, "ladder", g_rungTime))
      { EvalLadder(lo1, hi1); UpdatePanel(); }
   }
}
//+------------------------------------------------------------------+
