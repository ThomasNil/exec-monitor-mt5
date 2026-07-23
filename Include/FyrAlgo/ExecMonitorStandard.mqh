//+------------------------------------------------------------------+
//|                                         ExecMonitorStandard.mqh |
//|  The "Standard" on-chart dashboard: a CCanvas-drawn panel with    |
//|  two tabs (Execution / PnL), a Total overview per tab, a clickable |
//|  list (symbols under Execution, EAs/magics under PnL), and a      |
//|  drill-down detail view for the selected item.                    |
//|                                                                  |
//|  #include ExecMonitor.mqh and ExecMonitorPnL.mqh before this file. |
//|                                                                  |
//|  Heavier than the Light text panel by design -- that is exactly   |
//|  why both modes exist (InpDashboardMode). It only redraws on the  |
//|  timer tick or on a click, never per market tick, so cost stays   |
//|  modest. Fixed dark theme: it is a HUD meant to sit on a dark      |
//|  chart, not a document that follows an OS light/dark preference.   |
//|                                                                  |
//|  Interaction: clicks arrive via CHARTEVENT_CLICK (chart pixel     |
//|  coords), mapped to the panel's known screen rectangle. Bitmap    |
//|  labels don't capture clicks the way OBJ_BUTTON does, so the panel |
//|  reads the raw chart click and resolves the hit region itself     |
//|  from the layout it last drew.                                    |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

#include <Canvas\Canvas.mqh>

//--- FyrAlgo brand palette (see fyr-algo-web/assets/BRAND_KIT.md). Emerald is both the brand
//--- accent and the semantic "good" here (they coincide); orange is the semantic "warning".
#define EM_CLR_BG       C'14,20,32'
#define EM_CLR_BG2      C'18,26,40'
#define EM_CLR_EMERALD  C'31,224,166'
#define EM_CLR_EMDEEP   C'10,107,73'
#define EM_CLR_INK      C'243,246,248'
#define EM_CLR_MUTED    C'148,163,174'
#define EM_CLR_FAINT    C'91,102,114'
#define EM_CLR_ORANGE   C'255,138,91'
#define EM_CLR_CYAN     C'79,214,232'
#define EM_CLR_GRID     C'30,40,54'
#define EM_CLR_ROWSEL   C'22,34,50'

#define EM_STD_TAB_EXEC 0
#define EM_STD_TAB_PNL  1

//--- module state
CCanvas  g_em_std;
string   g_em_std_name    = "EM_StdPanel";
int      g_em_std_x       = 20;
int      g_em_std_y       = 20;
int      g_em_std_w       = 324;
int      g_em_std_h       = 378;
bool     g_em_std_ready   = false;

int      g_em_std_tab         = EM_STD_TAB_EXEC;
string   g_em_std_sel_symbol  = "";      // "" = Total (Execution tab)
bool     g_em_std_sel_magic_on = false;  // false = Total (PnL tab)
long     g_em_std_sel_magic   = 0;

//--- layout regions filled during draw, read back during click resolution
int      g_em_std_tab_y0 = 0, g_em_std_tab_y1 = 0;
int      g_em_std_list_y0 = 0;
int      g_em_std_row_h  = 22;
string   g_em_std_list_symbols[]; // list keys as last drawn (Execution tab)
long     g_em_std_list_magics[];  // list keys as last drawn (PnL tab)

//--- per-symbol aggregation built from the recent-events ring each draw
struct EMStdSymAgg
  {
   string symbol;
   int    trades;
   int    slip_n;   double slip_sum;
   int    exec_n;   double exec_sum;
   int    spread_n; double spread_sum;
  };

//+------------------------------------------------------------------+
//| Internal: short color helpers                                     |
//+------------------------------------------------------------------+
uint EM_Std_A(const color clr) { return ColorToARGB(clr, 255); }

void EM_Std_Font(const int size_tenths_px, const bool bold = false, const string name = "Segoe UI")
  {
   g_em_std.FontSet(name, size_tenths_px, bold ? FW_BOLD : FW_NORMAL);
  }

//+------------------------------------------------------------------+
//| Internal: build per-symbol aggregates from the recent ring.       |
//+------------------------------------------------------------------+
int EM_Std_BuildSymAgg(EMStdSymAgg &out[])
  {
   ArrayResize(out, 0);
   int rc = EM_RecentCount();
   for(int i = 0; i < rc; i++)
     {
      EMExecEvent ev;
      if(!EM_GetRecentEvent(i, ev)) continue;

      int idx = -1;
      int n = ArraySize(out);
      for(int k = 0; k < n; k++)
         if(out[k].symbol == ev.symbol) { idx = k; break; }
      if(idx < 0)
        {
         ArrayResize(out, n + 1);
         idx = n;
         out[idx].symbol = ev.symbol;
         out[idx].trades = 0;
         out[idx].slip_n = 0; out[idx].slip_sum = 0.0;
         out[idx].exec_n = 0; out[idx].exec_sum = 0.0;
         out[idx].spread_n = 0; out[idx].spread_sum = 0.0;
        }
      out[idx].trades++;
      if(ev.slippage_valid)     { out[idx].slip_n++;   out[idx].slip_sum   += ev.slippage_points; }
      if(ev.exec_metrics_valid) { out[idx].exec_n++;   out[idx].exec_sum   += (double)ev.execution_ms; }
      if(ev.has_spread_context) { out[idx].spread_n++; out[idx].spread_sum += ev.spread_at_fill_points; }
     }
   return ArraySize(out);
  }

//+------------------------------------------------------------------+
//| Internal: draw one KPI cell (label + value + unit).               |
//+------------------------------------------------------------------+
void EM_Std_Kpi(const int x, const int y, const int w, const string label,
                 const string value, const string unit, const color value_clr)
  {
   EM_Std_Font(90);
   g_em_std.TextOut(x, y, label, EM_Std_A(EM_CLR_FAINT), TA_LEFT | TA_TOP);
   EM_Std_Font(175, true, "Consolas");
   g_em_std.TextOut(x, y + 14, value, EM_Std_A(value_clr), TA_LEFT | TA_TOP);
   int vw = g_em_std.TextWidth(value);
   EM_Std_Font(105, false, "Consolas");
   g_em_std.TextOut(x + vw + 5, y + 22, unit, EM_Std_A(EM_CLR_MUTED), TA_LEFT | TA_TOP);
  }

//+------------------------------------------------------------------+
//| Internal: draw the header row (logo dot, wordmark, live).         |
//+------------------------------------------------------------------+
void EM_Std_DrawHeader()
  {
   // beacon dot echoing the logomark
   g_em_std.FillCircle(15, 16, 4, EM_Std_A(EM_CLR_EMERALD));
   g_em_std.FillCircle(15, 16, 2, EM_Std_A(EM_CLR_INK));

   EM_Std_Font(120, true);
   g_em_std.TextOut(28, 9, "ExecMonitor", EM_Std_A(EM_CLR_INK), TA_LEFT | TA_TOP);
   int ww = g_em_std.TextWidth("ExecMonitor");
   EM_Std_Font(105);
   g_em_std.TextOut(28 + ww + 5, 11, "· FyrAlgo", EM_Std_A(EM_CLR_FAINT), TA_LEFT | TA_TOP);

   g_em_std.FillCircle(g_em_std_w - 44, 15, 3, EM_Std_A(EM_CLR_EMERALD));
   EM_Std_Font(90, false);
   g_em_std.TextOut(g_em_std_w - 36, 11, "LIVE", EM_Std_A(EM_CLR_EMERALD), TA_LEFT | TA_TOP);

   g_em_std.LineHorizontal(0, g_em_std_w - 1, 30, EM_Std_A(EM_CLR_GRID));
  }

//+------------------------------------------------------------------+
//| Internal: sharing status strip along the bottom edge. A missing   |
//| WebRequest whitelist otherwise fails completely silently -- the   |
//| queue just grows and nothing on screen ever says so.              |
//+------------------------------------------------------------------+
void EM_Std_DrawStatus()
  {
   int state, queue; datetime last_ok;
   EM_Upload_GetStatus(state, queue, last_ok);

   color c = EM_CLR_FAINT;
   if(state == EM_UP_OK)      c = EM_CLR_EMERALD;
   if(state == EM_UP_BLOCKED) c = EM_CLR_ORANGE;
   if(state == EM_UP_ERROR)   c = EM_CLR_ORANGE;

   int y = g_em_std_h - 17;
   g_em_std.LineHorizontal(0, g_em_std_w - 1, y - 4, EM_Std_A(EM_CLR_GRID));
   g_em_std.FillCircle(12, y + 6, 3, EM_Std_A(c));
   EM_Std_Font(90);
   g_em_std.TextOut(21, y + 1, EM_Upload_StatusText(), EM_Std_A(c), TA_LEFT | TA_TOP);
  }

//+------------------------------------------------------------------+
//| Internal: draw the two tabs and record their hit band.           |
//+------------------------------------------------------------------+
void EM_Std_DrawTabs()
  {
   g_em_std_tab_y0 = 32;
   g_em_std_tab_y1 = 56;
   int half = g_em_std_w / 2;

   // Execution
   bool a0 = (g_em_std_tab == EM_STD_TAB_EXEC);
   g_em_std.FillRectangle(0, g_em_std_tab_y0, half - 1, g_em_std_tab_y1, EM_Std_A(a0 ? EM_CLR_BG2 : EM_CLR_BG));
   EM_Std_Font(105, a0);
   g_em_std.TextOut(half / 2, 39, "Execution", EM_Std_A(a0 ? EM_CLR_EMERALD : EM_CLR_MUTED), TA_CENTER | TA_TOP);
   if(a0) g_em_std.FillRectangle(0, g_em_std_tab_y1 - 2, half - 1, g_em_std_tab_y1, EM_Std_A(EM_CLR_EMERALD));

   // PnL
   bool a1 = (g_em_std_tab == EM_STD_TAB_PNL);
   g_em_std.FillRectangle(half, g_em_std_tab_y0, g_em_std_w - 1, g_em_std_tab_y1, EM_Std_A(a1 ? EM_CLR_BG2 : EM_CLR_BG));
   EM_Std_Font(105, a1);
   g_em_std.TextOut(half + half / 2, 39, "PnL", EM_Std_A(a1 ? EM_CLR_EMERALD : EM_CLR_MUTED), TA_CENTER | TA_TOP);
   if(a1) g_em_std.FillRectangle(half, g_em_std_tab_y1 - 2, g_em_std_w - 1, g_em_std_tab_y1, EM_Std_A(EM_CLR_EMERALD));

   g_em_std.LineHorizontal(0, g_em_std_w - 1, g_em_std_tab_y1, EM_Std_A(EM_CLR_GRID));
  }

//+------------------------------------------------------------------+
//| Internal: format helpers                                          |
//+------------------------------------------------------------------+
string EM_Std_Signed(const double v, const int digits)
  {
   return (v > 0 ? "+" : "") + DoubleToString(v, digits);
  }
color EM_Std_SlipColor(const double pts)
  {
   if(pts > 0.05) return EM_CLR_ORANGE;   // worse than requested
   if(pts < -0.05) return EM_CLR_EMERALD; // price improvement
   return EM_CLR_INK;
  }
color EM_Std_PnlColor(const double v)
  {
   if(v > 0) return EM_CLR_EMERALD;
   if(v < 0) return EM_CLR_ORANGE;
   return EM_CLR_INK;
  }

//+------------------------------------------------------------------+
//| Internal: draw the sparkline of recent slippage for a symbol.     |
//+------------------------------------------------------------------+
void EM_Std_SymbolSparkline(const string symbol, const int x, const int y, const int w, const int h)
  {
   double vals[]; int n = 0;
   int rc = EM_RecentCount();
   for(int i = 0; i < rc && n < 32; i++)
     {
      EMExecEvent ev;
      if(!EM_GetRecentEvent(i, ev)) continue;
      if(ev.symbol != symbol || !ev.slippage_valid) continue;
      ArrayResize(vals, n + 1);
      vals[n++] = ev.slippage_points; // most-recent-first
     }
   if(n < 2) return;

   double vmin = vals[0], vmax = vals[0];
   for(int i = 1; i < n; i++) { if(vals[i] < vmin) vmin = vals[i]; if(vals[i] > vmax) vmax = vals[i]; }
   double range = vmax - vmin; if(range < 1e-9) range = 1.0;

   int px_prev = 0, py_prev = 0;
   for(int i = 0; i < n; i++)
     {
      // reverse so oldest is on the left
      double val = vals[n - 1 - i];
      int px = x + (int)((double)i / (n - 1) * (w - 1));
      int py = y + h - 1 - (int)((val - vmin) / range * (h - 1));
      if(i > 0) g_em_std.Line(px_prev, py_prev, px, py, EM_Std_A(EM_CLR_EMERALD));
      px_prev = px; py_prev = py;
     }
  }

//+------------------------------------------------------------------+
//| Internal: Execution tab -- content area (Total or per-symbol).    |
//+------------------------------------------------------------------+
void EM_Std_DrawExecContent(const int cy)
  {
   int colw = g_em_std_w / 2;

   if(g_em_std_sel_symbol == "")
     {
      // Total overview (session-wide aggregates)
      EMAggregateStats st;
      EM_GetAggregateStats(st);
      EM_Std_Font(95);
      g_em_std.TextOut(12, cy, "TOTAL · this session", EM_Std_A(EM_CLR_MUTED), TA_LEFT | TA_TOP);

      double ping_ms = (double)TerminalInfoInteger(TERMINAL_PING_LAST) / 1000.0;
      EM_Std_Kpi(12,        cy + 18, colw, "Avg Slippage", EM_Std_Signed(st.avg_slippage_points, 1), "pts", EM_Std_SlipColor(st.avg_slippage_points));
      EM_Std_Kpi(colw + 6,  cy + 18, colw, "Avg Execution", DoubleToString(st.avg_execution_ms, 0), "ms", EM_CLR_INK);
      EM_Std_Kpi(12,        cy + 62, colw, "Spread @ Fill", DoubleToString(st.avg_spread_at_fill_points, 1), "pts", EM_CLR_INK);
      EM_Std_Kpi(colw + 6,  cy + 62, colw, "Ping", DoubleToString(ping_ms, 0), "ms", EM_CLR_CYAN);

      EM_Std_Font(95);
      g_em_std.TextOut(12, cy + 104, StringFormat("%d trades  ·  %d timed", st.trade_count, st.timed_count),
                       EM_Std_A(EM_CLR_FAINT), TA_LEFT | TA_TOP);
     }
   else
     {
      // Per-symbol detail
      EMStdSymAgg agg[];
      int an = EM_Std_BuildSymAgg(agg);
      int found = -1;
      for(int i = 0; i < an; i++) if(agg[i].symbol == g_em_std_sel_symbol) { found = i; break; }

      EM_Std_Font(120, true);
      g_em_std.TextOut(12, cy, g_em_std_sel_symbol, EM_Std_A(EM_CLR_INK), TA_LEFT | TA_TOP);
      EM_Std_Font(95);
      g_em_std.TextOut(g_em_std_w - 12,
                       cy + 3,
                       (found >= 0 ? StringFormat("%d recent", agg[found].trades) : "no recent data"),
                       EM_Std_A(EM_CLR_FAINT), TA_RIGHT | TA_TOP);

      if(found >= 0)
        {
         double avg_slip   = (agg[found].slip_n   > 0) ? agg[found].slip_sum   / agg[found].slip_n   : 0.0;
         double avg_exec   = (agg[found].exec_n   > 0) ? agg[found].exec_sum   / agg[found].exec_n   : 0.0;
         double avg_spread = (agg[found].spread_n > 0) ? agg[found].spread_sum / agg[found].spread_n : 0.0;
         EM_Std_Kpi(12,       cy + 20, colw, "Avg Slippage", EM_Std_Signed(avg_slip, 1), "pts", EM_Std_SlipColor(avg_slip));
         EM_Std_Kpi(colw + 6, cy + 20, colw, "Avg Execution", DoubleToString(avg_exec, 0), "ms", EM_CLR_INK);
         EM_Std_Kpi(12,       cy + 62, colw, "Spread @ Fill", DoubleToString(avg_spread, 1), "pts", EM_CLR_INK);

         EM_Std_SymbolSparkline(g_em_std_sel_symbol, colw + 6, cy + 66, colw - 20, 28);
        }
     }
  }

//+------------------------------------------------------------------+
//| Internal: Execution tab -- the symbol list (Total + per symbol).  |
//+------------------------------------------------------------------+
void EM_Std_DrawExecList(const int ly)
  {
   g_em_std_list_y0 = ly;
   ArrayResize(g_em_std_list_symbols, 0);

   EMStdSymAgg agg[];
   int an = EM_Std_BuildSymAgg(agg);

   // Total row first, then symbols by trade count (simple selection sort, small n).
   for(int i = 0; i < an; i++)
      for(int k = i + 1; k < an; k++)
         if(agg[k].trades > agg[i].trades) { EMStdSymAgg t = agg[i]; agg[i] = agg[k]; agg[k] = t; }

   int max_rows = (g_em_std_h - ly - 22) / g_em_std_row_h; // -22 leaves the status strip room
   int row = 0;

   // "Total" pseudo-row
   {
      int ry = ly + row * g_em_std_row_h;
      bool sel = (g_em_std_sel_symbol == "");
      if(sel)
        {
         g_em_std.FillRectangle(0, ry, g_em_std_w - 1, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_ROWSEL));
         g_em_std.FillRectangle(0, ry, 2, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_EMERALD));
        }
      EM_Std_Font(105, sel);
      g_em_std.TextOut(12, ry + 4, "Total", EM_Std_A(sel ? EM_CLR_INK : EM_CLR_MUTED), TA_LEFT | TA_TOP);
      ArrayResize(g_em_std_list_symbols, 1);
      g_em_std_list_symbols[0] = ""; // "" key = Total
      row++;
   }

   for(int i = 0; i < an && row < max_rows; i++)
     {
      int ry = ly + row * g_em_std_row_h;
      bool sel = (g_em_std_sel_symbol == agg[i].symbol);
      if(sel)
        {
         g_em_std.FillRectangle(0, ry, g_em_std_w - 1, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_ROWSEL));
         g_em_std.FillRectangle(0, ry, 2, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_EMERALD));
        }
      double avg_slip = (agg[i].slip_n > 0) ? agg[i].slip_sum / agg[i].slip_n : 0.0;

      EM_Std_Font(105, sel);
      g_em_std.TextOut(12, ry + 4, agg[i].symbol, EM_Std_A(EM_CLR_INK), TA_LEFT | TA_TOP);
      EM_Std_Font(100, false, "Consolas");
      g_em_std.TextOut(g_em_std_w - 58, ry + 4,
                       (agg[i].slip_n > 0 ? EM_Std_Signed(avg_slip, 1) : "—"),
                       EM_Std_A(agg[i].slip_n > 0 ? EM_Std_SlipColor(avg_slip) : EM_CLR_FAINT), TA_RIGHT | TA_TOP);
      g_em_std.TextOut(g_em_std_w - 10, ry + 4, IntegerToString(agg[i].trades),
                       EM_Std_A(EM_CLR_FAINT), TA_RIGHT | TA_TOP);

      int n = ArraySize(g_em_std_list_symbols);
      ArrayResize(g_em_std_list_symbols, n + 1);
      g_em_std_list_symbols[n] = agg[i].symbol;
      row++;
     }
  }

//+------------------------------------------------------------------+
//| Internal: PnL tab -- content area (Total or per-EA).              |
//+------------------------------------------------------------------+
void EM_Std_DrawPnlContent(const int cy)
  {
   int colw = g_em_std_w / 2;

   if(!g_em_std_sel_magic_on)
     {
      double total; int closed, wins;
      EM_PnL_GetTotals(total, closed, wins);
      double wr = (closed > 0) ? 100.0 * wins / closed : 0.0;

      EM_Std_Font(95);
      g_em_std.TextOut(12, cy, "TOTAL · today", EM_Std_A(EM_CLR_MUTED), TA_LEFT | TA_TOP);
      EM_Std_Kpi(12,       cy + 18, colw, "Net PnL", EM_Std_Signed(total, 2), AccountInfoString(ACCOUNT_CURRENCY), EM_Std_PnlColor(total));
      EM_Std_Kpi(colw + 6, cy + 18, colw, "Win Rate", DoubleToString(wr, 0), "%", EM_CLR_INK);
      EM_Std_Kpi(12,       cy + 62, colw, "Closed", IntegerToString(closed), "trades", EM_CLR_INK);
     }
   else
     {
      int cnt = EM_PnL_Count();
      EMPnLEntry e; bool found = false;
      for(int i = 0; i < cnt; i++)
        {
         EMPnLEntry tmp;
         if(EM_PnL_GetEntry(i, tmp) && tmp.magic == g_em_std_sel_magic) { e = tmp; found = true; break; }
        }
      EM_Std_Font(120, true);
      g_em_std.TextOut(12, cy, "Magic " + IntegerToString(g_em_std_sel_magic), EM_Std_A(EM_CLR_INK), TA_LEFT | TA_TOP);
      if(found)
        {
         double wr = (e.closed_trades > 0) ? 100.0 * e.wins / e.closed_trades : 0.0;
         if(e.comment != "")
           {
            EM_Std_Font(95);
            g_em_std.TextOut(g_em_std_w - 12, cy + 3, e.comment, EM_Std_A(EM_CLR_FAINT), TA_RIGHT | TA_TOP);
           }
         EM_Std_Kpi(12,       cy + 20, colw, "Net PnL", EM_Std_Signed(e.net_pnl, 2), AccountInfoString(ACCOUNT_CURRENCY), EM_Std_PnlColor(e.net_pnl));
         EM_Std_Kpi(colw + 6, cy + 20, colw, "Win Rate", DoubleToString(wr, 0), "%", EM_CLR_INK);
         EM_Std_Kpi(12,       cy + 62, colw, "Closed", IntegerToString(e.closed_trades), "trades", EM_CLR_INK);
        }
     }
  }

//+------------------------------------------------------------------+
//| Internal: PnL tab -- the EA/magic list.                          |
//+------------------------------------------------------------------+
void EM_Std_DrawPnlList(const int ly)
  {
   g_em_std_list_y0 = ly;
   ArrayResize(g_em_std_list_magics, 0);

   int cnt = EM_PnL_Count();
   EMPnLEntry items[];
   ArrayResize(items, cnt);
   for(int i = 0; i < cnt; i++) EM_PnL_GetEntry(i, items[i]);
   // sort by net PnL descending
   for(int i = 0; i < cnt; i++)
      for(int k = i + 1; k < cnt; k++)
         if(items[k].net_pnl > items[i].net_pnl) { EMPnLEntry t = items[i]; items[i] = items[k]; items[k] = t; }

   int max_rows = (g_em_std_h - ly - 22) / g_em_std_row_h; // -22 leaves the status strip room
   int row = 0;

   // "Total" pseudo-row
   {
      int ry = ly + row * g_em_std_row_h;
      bool sel = (!g_em_std_sel_magic_on);
      if(sel)
        {
         g_em_std.FillRectangle(0, ry, g_em_std_w - 1, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_ROWSEL));
         g_em_std.FillRectangle(0, ry, 2, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_EMERALD));
        }
      EM_Std_Font(105, sel);
      g_em_std.TextOut(12, ry + 4, "Total", EM_Std_A(sel ? EM_CLR_INK : EM_CLR_MUTED), TA_LEFT | TA_TOP);
      row++;
   }

   for(int i = 0; i < cnt && row < max_rows; i++)
     {
      int ry = ly + row * g_em_std_row_h;
      bool sel = (g_em_std_sel_magic_on && g_em_std_sel_magic == items[i].magic);
      if(sel)
        {
         g_em_std.FillRectangle(0, ry, g_em_std_w - 1, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_ROWSEL));
         g_em_std.FillRectangle(0, ry, 2, ry + g_em_std_row_h - 1, EM_Std_A(EM_CLR_EMERALD));
        }
      EM_Std_Font(105, sel);
      string lbl = (items[i].magic == 0 ? "Manual / 0" : "Magic " + IntegerToString(items[i].magic));
      g_em_std.TextOut(12, ry + 4, lbl, EM_Std_A(EM_CLR_INK), TA_LEFT | TA_TOP);
      EM_Std_Font(100, false, "Consolas");
      g_em_std.TextOut(g_em_std_w - 52, ry + 4, EM_Std_Signed(items[i].net_pnl, 0),
                       EM_Std_A(EM_Std_PnlColor(items[i].net_pnl)), TA_RIGHT | TA_TOP);
      g_em_std.TextOut(g_em_std_w - 10, ry + 4, IntegerToString(items[i].closed_trades),
                       EM_Std_A(EM_CLR_FAINT), TA_RIGHT | TA_TOP);

      int n = ArraySize(g_em_std_list_magics);
      ArrayResize(g_em_std_list_magics, n + 1);
      g_em_std_list_magics[n] = items[i].magic;
      row++;
     }
  }

//+------------------------------------------------------------------+
//| Public: create the panel. Call once from OnInit.                  |
//+------------------------------------------------------------------+
bool EM_Std_Init(const int x, const int y)
  {
   g_em_std_x = x;
   g_em_std_y = y;
   if(!g_em_std.CreateBitmapLabel(g_em_std_name, x, y, g_em_std_w, g_em_std_h, COLOR_FORMAT_XRGB_NOALPHA))
     {
      Print("ExecMonitor: Standard panel CreateBitmapLabel failed, error ", GetLastError());
      return false;
     }
   ObjectSetInteger(0, g_em_std_name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
   ObjectSetInteger(0, g_em_std_name, OBJPROP_SELECTABLE, false);
   ObjectSetInteger(0, g_em_std_name, OBJPROP_HIDDEN, true);
   g_em_std_ready = true;
   return true;
  }

//+------------------------------------------------------------------+
//| Public: redraw. Call from OnTimer.                                |
//+------------------------------------------------------------------+
void EM_Std_Update()
  {
   if(!g_em_std_ready) return;

   g_em_std.Erase(EM_Std_A(EM_CLR_BG));
   g_em_std.Rectangle(0, 0, g_em_std_w - 1, g_em_std_h - 1, EM_Std_A(EM_CLR_EMDEEP));

   EM_Std_DrawHeader();
   EM_Std_DrawTabs();

   int content_y = 64;
   int list_y    = 190;
   g_em_std.LineHorizontal(0, g_em_std_w - 1, list_y - 8, EM_Std_A(EM_CLR_GRID));
   EM_Std_DrawStatus();

   if(g_em_std_tab == EM_STD_TAB_EXEC)
     {
      EM_Std_DrawExecContent(content_y);
      EM_Std_DrawExecList(list_y);
     }
   else
     {
      EM_Std_DrawPnlContent(content_y);
      EM_Std_DrawPnlList(list_y);
     }

   g_em_std.Update(true);
  }

//+------------------------------------------------------------------+
//| Public: destroy. Call from OnDeinit.                              |
//+------------------------------------------------------------------+
void EM_Std_Destroy()
  {
   if(g_em_std_ready)
     {
      g_em_std.Destroy();
      g_em_std_ready = false;
     }
  }

//+------------------------------------------------------------------+
//| Public: handle a chart click. Call from OnChartEvent for          |
//| CHARTEVENT_CLICK, passing the raw chart pixel coordinates.        |
//| Returns true if the click hit the panel (and a redraw is due).    |
//+------------------------------------------------------------------+
bool EM_Std_OnClick(const int chart_x, const int chart_y)
  {
   if(!g_em_std_ready) return false;
   int lx = chart_x - g_em_std_x;
   int ly = chart_y - g_em_std_y;
   if(lx < 0 || ly < 0 || lx >= g_em_std_w || ly >= g_em_std_h) return false;

   // tab band
   if(ly >= g_em_std_tab_y0 && ly <= g_em_std_tab_y1)
     {
      g_em_std_tab = (lx < g_em_std_w / 2) ? EM_STD_TAB_EXEC : EM_STD_TAB_PNL;
      EM_Std_Update();
      return true;
     }

   // list rows
   if(ly >= g_em_std_list_y0)
     {
      int row = (ly - g_em_std_list_y0) / g_em_std_row_h;
      if(g_em_std_tab == EM_STD_TAB_EXEC)
        {
         if(row >= 0 && row < ArraySize(g_em_std_list_symbols))
           {
            g_em_std_sel_symbol = g_em_std_list_symbols[row];
            EM_Std_Update();
            return true;
           }
        }
      else
        {
         if(row == 0)
           {
            g_em_std_sel_magic_on = false;
            EM_Std_Update();
            return true;
           }
         int mi = row - 1;
         if(mi >= 0 && mi < ArraySize(g_em_std_list_magics))
           {
            g_em_std_sel_magic_on = true;
            g_em_std_sel_magic    = g_em_std_list_magics[mi];
            EM_Std_Update();
            return true;
           }
        }
     }

   return true; // click was inside the panel even if it hit dead space
  }
