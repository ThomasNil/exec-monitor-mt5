//+------------------------------------------------------------------+
//|                                             ExecMonitorPanel.mqh |
//|  The "Light" on-chart dashboard for ExecMonitor.mqh: a handful of  |
//|  OBJ_LABEL lines, cheap to redraw on every timer tick. For users   |
//|  who want the numbers with minimal resource cost -- the richer,    |
//|  clickable canvas panel is ExecMonitorStandard.mqh.               |
//|                                                                  |
//|  Text colour follows the user's InpPanelTextColor, but a few       |
//|  values are semantically colour-coded (emerald = good / price      |
//|  improvement, orange = worse than requested) to stay consistent    |
//|  with the Standard panel and the FyrAlgo brand palette.            |
//|                                                                  |
//|  #include ExecMonitor.mqh before this file.                      |
//+------------------------------------------------------------------+
#property copyright "FyrAlgo"

#define EM_PANEL_PREFIX "EM_Panel_"

//--- brand palette (inline literals, so this header shares no macros with ExecMonitorStandard.mqh)
#define EM_LT_EMERALD ((color)C'31,224,166')
#define EM_LT_ORANGE  ((color)C'255,138,91')
#define EM_LT_CYAN    ((color)C'79,214,232')
#define EM_LT_FAINT   ((color)C'120,132,145')

//+------------------------------------------------------------------+
//| Internal: create or update one label line, with its own colour.  |
//+------------------------------------------------------------------+
void EM_PanelSetLine(const int line_index, const string text, const int x, const int y,
                      const color text_color)
  {
   string name = EM_PANEL_PREFIX + "Line" + IntegerToString(line_index);
   if(ObjectFind(0, name) < 0)
     {
      ObjectCreate(0, name, OBJ_LABEL, 0, 0, 0);
      ObjectSetInteger(0, name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, name, OBJPROP_XDISTANCE, x);
      ObjectSetString(0, name, OBJPROP_FONT, "Consolas");
      ObjectSetInteger(0, name, OBJPROP_FONTSIZE, 9);
      ObjectSetInteger(0, name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, name, OBJPROP_HIDDEN, true);
     }
   ObjectSetInteger(0, name, OBJPROP_YDISTANCE, y + line_index * 15);
   ObjectSetInteger(0, name, OBJPROP_COLOR, text_color);
   ObjectSetString(0, name, OBJPROP_TEXT, text);
  }

//+------------------------------------------------------------------+
//| Internal: semantic colour for a slippage value (points).         |
//+------------------------------------------------------------------+
color EM_PanelSlipColor(const double pts, const color base)
  {
   if(pts > 0.05) return EM_LT_ORANGE;    // worse than requested
   if(pts < -0.05) return EM_LT_EMERALD;  // price improvement
   return base;
  }

//+------------------------------------------------------------------+
//| Public: draw/refresh the Light dashboard. Call from OnTimer.      |
//+------------------------------------------------------------------+
void EM_PanelUpdate(const int x, const int y, const color text_color, const color bg_color)
  {
   EMAggregateStats stats;
   EM_GetAggregateStats(stats);

   int line_count = 8;   // 7 metric lines + the sharing status line
   string bg_name = EM_PANEL_PREFIX + "Background";
   if(ObjectFind(0, bg_name) < 0)
     {
      ObjectCreate(0, bg_name, OBJ_RECTANGLE_LABEL, 0, 0, 0);
      ObjectSetInteger(0, bg_name, OBJPROP_CORNER, CORNER_LEFT_UPPER);
      ObjectSetInteger(0, bg_name, OBJPROP_XSIZE, 264);
      ObjectSetInteger(0, bg_name, OBJPROP_BACK, false);
      ObjectSetInteger(0, bg_name, OBJPROP_SELECTABLE, false);
      ObjectSetInteger(0, bg_name, OBJPROP_HIDDEN, true);
      // subtle emerald hairline border, matching the Standard panel
      ObjectSetInteger(0, bg_name, OBJPROP_BORDER_TYPE, BORDER_FLAT);
     }
   ObjectSetInteger(0, bg_name, OBJPROP_XDISTANCE, x - 6);
   ObjectSetInteger(0, bg_name, OBJPROP_YDISTANCE, y - 6);
   ObjectSetInteger(0, bg_name, OBJPROP_YSIZE, line_count * 15 + 12);
   ObjectSetInteger(0, bg_name, OBJPROP_BGCOLOR, bg_color);
   ObjectSetInteger(0, bg_name, OBJPROP_COLOR, (color)C'10,107,73'); // emerald-deep frame

   double current_spread = 0.0;
   bool   has_spread = EM_GetCurrentSpread(_Symbol, current_spread);

   EMExecEvent last_ev;
   bool has_last = EM_GetLastEvent(last_ev);

   double ping_ms = (double)TerminalInfoInteger(TERMINAL_PING_LAST) / 1000.0;

   EM_PanelSetLine(0, "ExecMonitor  ·  FyrAlgo", x, y, EM_LT_EMERALD);
   EM_PanelSetLine(1, StringFormat("Trades (session): %d  (%d timed)", stats.trade_count, stats.timed_count),
                   x, y, text_color);
   EM_PanelSetLine(2, StringFormat("Avg exec time:    %.0f ms", stats.avg_execution_ms), x, y, text_color);
   EM_PanelSetLine(3, StringFormat("Avg slippage:     %+.2f pts (%+.2f)", stats.avg_slippage_points,
                                    stats.avg_slippage_money),
                   x, y, EM_PanelSlipColor(stats.avg_slippage_points, text_color));
   EM_PanelSetLine(4, StringFormat("Avg spread @ fill:%.2f pts", stats.avg_spread_at_fill_points),
                   x, y, text_color);
   EM_PanelSetLine(5, StringFormat("Spread now (%s): %s", _Symbol,
                                    has_spread ? StringFormat("%.2f pts", current_spread) : "n/a"),
                   x, y, text_color);
   EM_PanelSetLine(6, StringFormat("Ping: %.0f ms   |   Last: %s", ping_ms,
                                    has_last ? StringFormat("%s %s %+.2fpts", last_ev.symbol, last_ev.deal_type,
                                                             last_ev.slippage_points) : "--"),
                   x, y, has_last ? EM_PanelSlipColor(last_ev.slippage_points, text_color) : EM_LT_FAINT);

   // Sharing status. A missing WebRequest whitelist otherwise fails silently -- the local queue
   // grows and nothing ever tells the trader their data isn't reaching the index.
   int up_state, up_queue; datetime up_last_ok;
   EM_Upload_GetStatus(up_state, up_queue, up_last_ok);
   color up_clr = EM_LT_FAINT;
   if(up_state == EM_UP_OK)                                  up_clr = EM_LT_EMERALD;
   if(up_state == EM_UP_BLOCKED || up_state == EM_UP_ERROR)   up_clr = EM_LT_ORANGE;
   EM_PanelSetLine(7, EM_Upload_StatusText(), x, y, up_clr);
  }

//+------------------------------------------------------------------+
//| Public: remove all panel objects. Call from OnDeinit.              |
//+------------------------------------------------------------------+
void EM_PanelDestroy()
  {
   ObjectsDeleteAll(0, EM_PANEL_PREFIX);
  }
