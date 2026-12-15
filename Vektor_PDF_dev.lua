-- VECTRIC LUA SCRIPT
--[[
  Vektor_PDF  -  exportiert Vektoren als PDF mit einstellbarer Linienstaerke,
                 automatischer Bemassung und Beschriftung
  Fuer Aspire / VCarve (Gadget-API)

  Installation:
    Ordner "Vektor_PDF" (mit Vektor_PDF.lua und Vektor_PDF.htm) nach
    C:\Users\Public\Documents\Vectric Files\Gadgets\<Programm> V12.5\  kopieren
]]

local G_version = "dev"         -- wird von MakeRelease.ps1 beim Release ersetzt (nicht von Hand aendern)
local G_subVersion = "development"
local G_title = "Vektor_PDF"
-- Anzeige z. B. "1.4.0 beta.1" bzw. "dev development"
local function VersionText()
  if G_subVersion ~= nil and G_subVersion ~= "" then return G_version .. " " .. G_subVersion end
  return G_version
end

-- Meldungsfenster: VCarve bricht lange Zeilen nicht selbst um -> zu lange Zeilen hier umbrechen
-- (bei Leerzeichen, Komma oder \ /, sonst hart nach MSG_WRAP Zeichen)
local MSG_WRAP = 100
local function WrapText(s, n)
  local out = {}
  for ln in (tostring(s) .. "\n"):gmatch("(.-)\n") do
    local line = ln
    while #line > n do
      local cut = nil
      for i = n, math.floor(n / 2), -1 do
        local ch = line:sub(i, i)
        if ch == " " or ch == "," or ch == "\\" or ch == "/" then cut = i; break end
      end
      cut = cut or n
      out[#out + 1] = (line:sub(1, cut):gsub("%s+$", ""))
      line = line:sub(cut + 1):gsub("^%s+", "")
    end
    out[#out + 1] = line
  end
  return table.concat(out, "\n")
end
local function DisplayMessageBox(msg) return _G.DisplayMessageBox(WrapText(msg, MSG_WRAP)) end

local atan2 = math.atan2 or math.atan
local MM = 72 / 25.4            -- Punkte je mm (PDF-Einheit)
local EXT_GAP = 2 * MM          -- Abstand der Masshilfslinien zum Bauteil
-- Farbauswahl im Dialog (Index 1..5) -> RGB 0..1
local COLORS = {
  { 0, 0, 0 },          -- schwarz
  { 0, 0.35, 0.8 },     -- blau
  { 0.85, 0, 0 },       -- rot
  { 0, 0.55, 0.2 },     -- gruen
  { 0.45, 0.45, 0.45 }, -- grau
}
local function ColorOps(index)                -- PDF-Operatoren fuer Strich- und Fuellfarbe
  local rgb = COLORS[index] or COLORS[1]
  local col = string.format("%.3f %.3f %.3f", rgb[1], rgb[2], rgb[3])
  return col .. " RG " .. col .. " rg"
end
local skipped = 0
local vdims = {}                    -- gesammelte Vectric-Bemassungen { obj, sheet }
local vdim_ok, vdim_unsure = 0, 0
local vdim_subst = 0                -- davon automatisch ergaenzt (mit * markiert)
local subst_on = false              -- Schalter "Nicht lesbare Vectric-Masse ersetzen (*)"
local use_vdims = false             -- Vectric-Masse nur aus eingeschalteten Layern (wie in VCarve angezeigt)
local vdims_off = false             -- Schalter "Vectric-Bemassung aus": keine Vectric-Masse ins PDF
local diag_path = nil               -- Datei fuer die Vectric-Mass-Diagnose (vdim_diag.txt im Gadget-Ordner)
local diag_lines = {}               -- Zeilen der Diagnose (eine je Vectric-Bemassung)
local row_diag_done = false         -- Reihenbemassungs-Diagnose schon geschrieben
local layer_colors = {}                          -- Layer-Id -> Farbe (fuer "Nur ausgewaehlte")
local layer_color_ok, layer_color_fail = 0, 0   -- Layerfarben gelesen / nicht lesbar
local layer_color_diag = nil

-- Farbe eines Layers als { r, g, b } (0..1) lesen; je nach API-Version unterschiedlich
local function ToRGB(a, b, c)
  if type(a) == "number" and type(b) == "number" and type(c) == "number" then
    if a > 1 or b > 1 or c > 1 then return { a / 255, b / 255, c / 255 } end
    return { a, b, c }
  end
  if type(a) == "number" then                      -- Windows-COLORREF 0x00BBGGRR
    local v = math.floor(a)
    return { (v % 256) / 255, (math.floor(v / 256) % 256) / 255, (math.floor(v / 65536) % 256) / 255 }
  end
  if a ~= nil and type(a) ~= "string" and type(a) ~= "boolean" then   -- Objekt mit Farbanteilen
    for _, k in ipairs({ { "Red", "Green", "Blue" }, { "R", "G", "B" }, { "r", "g", "b" } }) do
      local ok, r, g, bl = pcall(function() return a[k[1]], a[k[2]], a[k[3]] end)
      if ok and type(r) == "number" and type(g) == "number" and type(bl) == "number" then
        return ToRGB(r, g, bl)
      end
    end
  end
  return nil
end
local function LayerColour(layer)
  for _, key in ipairs({ "Colour", "Color", "GetColour", "GetColor", "ColourRGB", "LayerColour" }) do
    local ok, v = pcall(function() return layer[key] end)
    if ok and v ~= nil then
      local rgb
      if type(v) == "function" then
        local ok2, a, b, c = pcall(v, layer)
        if ok2 then rgb = ToRGB(a, b, c) end
      else
        rgb = ToRGB(v)
      end
      if rgb then return rgb end
    end
  end
  -- Diagnose fuer die Abschlussmeldung, falls nichts lesbar war
  if layer_color_diag == nil then
    local found = {}
    for _, key in ipairs({ "Colour", "Color", "GetColour", "GetColor", "ColourRGB", "LayerColour" }) do
      local ok, v = pcall(function() return layer[key] end)
      if ok and v ~= nil then found[#found + 1] = key .. "=" .. type(v) end
    end
    layer_color_diag = (#found > 0) and table.concat(found, ", ") or "keine Farb-Eigenschaft gefunden"
  end
  return nil
end
local straight_bez = 0   -- gerade Bezier-Kurven, die als Linie behandelt werden
local skipped_dims = 0   -- davon Vectric-Bemassungen (CadLinearDimensioningObject usw.)
local bezier_fallback = 0

-- ------------------------------------------------------------------
-- Text-Hilfen
-- ------------------------------------------------------------------
-- UTF-8 (ae, oe, ue, ss, Grad ...) -> Latin-1 fuer PDF WinAnsi
local function ToLatin1(s)
  return (s:gsub("([\194\195])([\128-\191])", function(a, b)
    return string.char((a:byte() - 192) * 64 + (b:byte() - 128))
  end))
end

local function PdfStr(s)
  return "(" .. ToLatin1(s):gsub("[()\\]", "\\%0") .. ")"
end

local function TextWidth(s, size)            -- Naeherung Helvetica
  return #ToLatin1(s) * size * 0.54
end

local function f(v) return string.format("%.3f", v) end

-- ------------------------------------------------------------------
-- Geometrie
-- ------------------------------------------------------------------
local function ArcPoints(x1, y1, x2, y2, bulge, seg_len)
  local dx, dy = x2 - x1, y2 - y1
  local c = math.sqrt(dx * dx + dy * dy)
  if c < 1e-9 or math.abs(bulge) < 1e-9 then return { { x2, y2 } } end
  local mx, my = (x1 + x2) / 2, (y1 + y2) / 2
  local lx, ly = -dy / c, dx / c
  local off = c * (1 - bulge * bulge) / (4 * bulge)
  local cx, cy = mx + lx * off, my + ly * off
  local r = math.sqrt((x1 - cx) ^ 2 + (y1 - cy) ^ 2)
  local sweep = 4 * math.atan(bulge)
  local a1 = atan2(y1 - cy, x1 - cx)
  local n = math.max(8, math.ceil(math.abs(sweep) * r / seg_len))
  local pts = {}
  for i = 1, n do
    local a = a1 + sweep * i / n
    pts[#pts + 1] = { cx + r * math.cos(a), cy + r * math.sin(a) }
  end
  pts[#pts] = { x2, y2 }
  return pts
end

-- Kontrollpunkt i (1 oder 2) einer Bezier-Kurve lesen.
-- Die Vectric-API liefert ihn je nach Version als Eigenschaft oder Methode.
local function BezierControl(bez, i)
  local names = { "ControlPoint" .. i, "ControlPoint" .. i .. "2D", "GetControlPoint" .. i }
  for _, name in ipairs(names) do
    local ok, v = pcall(function() return bez[name] end)
    if ok and type(v) == "function" then ok, v = pcall(v, bez) end
    if ok and v ~= nil then
      local okxy, x, y = pcall(function() return v.X, v.Y end)
      if okxy and type(x) == "number" and type(y) == "number" then return { x, y } end
    end
  end
  local ok, v = pcall(function() return bez:ControlPoint(i) end)
  if ok and v ~= nil then
    local okxy, x, y = pcall(function() return v.X, v.Y end)
    if okxy and type(x) == "number" then return { x, y } end
  end
  return nil
end

-- Falls keine Kontrollpunkte lesbar sind: Kurve ueber eine
-- "Punkt bei Parameter t"-Funktion abtasten (Name je nach API-Version).
local function BezierSample(span, bez, n)
  local names = { "PointAtParameter", "GetPointAtParameter", "PointAtParam",
                  "GetPointAtParam", "PointAt", "GetPointAt", "Evaluate", "PointAtT" }
  for _, obj in ipairs({ bez, span }) do
    for _, name in ipairs(names) do
      local ok, fn = pcall(function() return obj[name] end)
      if ok and type(fn) == "function" then
        local okp, pt = pcall(fn, obj, 0.5)
        local okxy, x = pcall(function() return pt.X end)
        if okp and okxy and type(x) == "number" then
          local pts = {}
          for i = 1, n do
            local _, q = pcall(fn, obj, i / n)
            pts[#pts + 1] = { q.X, q.Y }
          end
          return pts
        end
      end
    end
  end
  return nil
end

-- Diagnose: welche Eigenschaften/Methoden bietet die Bezier-Kurve an?
local bezier_info = nil
local function BezierDiagnose(bez)
  if bezier_info then return end
  local parts = {}
  if type(class_info) == "function" then
    local ok, ci = pcall(class_info, bez)
    if ok and ci then
      parts[#parts + 1] = "Klasse: " .. tostring(ci.name)
      local m = {}
      if type(ci.methods) == "table" then for k in pairs(ci.methods) do m[#m + 1] = tostring(k) end end
      table.sort(m)
      parts[#parts + 1] = "Methoden: " .. table.concat(m, ", ")
      local a = {}
      if type(ci.attributes) == "table" then for _, v in pairs(ci.attributes) do a[#a + 1] = tostring(v) end end
      table.sort(a)
      parts[#parts + 1] = "Eigenschaften: " .. table.concat(a, ", ")
    end
  end
  if #parts == 0 then parts[1] = "Typ: " .. tostring(bez) .. " (class_info nicht verfuegbar)" end
  bezier_info = table.concat(parts, "\n")
end

-- Mittelpunkt, Radius und Punkt in der Bogenmitte (fuer die Radius-Bemassung)
local function ArcInfo(x1, y1, x2, y2, bulge)
  local dx, dy = x2 - x1, y2 - y1
  local c = math.sqrt(dx * dx + dy * dy)
  if c < 1e-9 or math.abs(bulge) < 1e-9 then return nil end
  local mx, my = (x1 + x2) / 2, (y1 + y2) / 2
  local lx, ly = -dy / c, dx / c
  local off = c * (1 - bulge * bulge) / (4 * bulge)
  local cx, cy = mx + lx * off, my + ly * off
  local r = math.sqrt((x1 - cx) ^ 2 + (y1 - cy) ^ 2)
  local sa = atan2(y1 - cy, x1 - cx)
  local am = sa + 2 * math.atan(bulge)                         -- halber Bogenwinkel
  return { cx = cx, cy = cy, r = r, px = cx + r * math.cos(am), py = cy + r * math.sin(am),
           sa = sa, sw = 4 * math.atan(bulge) }                -- Startwinkel, Bogenwinkel
end

-- Ecken zwischen zwei aufeinanderfolgenden Geraden -> { {vx,vy,ax,ay,bx,by,deg}, ... }
local function PathCorners(p)
  local corners, segs, n = {}, p.segs, #p.segs
  local last = p.closed and n or n - 1
  for i = 1, last do
    local s1, s2 = segs[i], segs[(i % n) + 1]
    if s1 and s2 and (i < n or p.closed) and
       math.abs(s1[3] - s2[1]) + math.abs(s1[4] - s2[2]) < 1e-6 then
      local a1 = atan2(s1[2] - s1[4], s1[1] - s1[3])     -- vom Scheitel zurueck
      local a2 = atan2(s2[4] - s2[2], s2[3] - s2[1])     -- vom Scheitel weiter
      local d = math.abs(a2 - a1)
      if d > math.pi then d = 2 * math.pi - d end
      corners[#corners + 1] = { s1[3], s1[4], s1[1], s1[2], s2[3], s2[4], d * 180 / math.pi }
    end
  end
  return corners
end

-- Bezier-Kurve, die ein Kreisbogen ist (z. B. Verrundung)? -> wie ArcInfo, sonst nil
-- at(t) liefert den Kurvenpunkt bei t (0..1)
local function BezierArcInfo(x0, y0, x3, y3, at)
  local mx, my = at(0.5)
  if not mx then return nil end
  -- Kreis durch Anfang, Mitte, Ende
  local ax, ay, bx, by = mx - x0, my - y0, x3 - x0, y3 - y0
  local d = 2 * (ax * by - ay * bx)
  if math.abs(d) < 1e-12 then return nil end
  local a2, b2 = ax * ax + ay * ay, bx * bx + by * by
  local ux, uy = (by * a2 - ay * b2) / d, (ax * b2 - bx * a2) / d
  local cx, cy = x0 + ux, y0 + uy
  local r = math.sqrt(ux * ux + uy * uy)
  local chord = math.sqrt(bx * bx + by * by)
  local sag = math.abs(ax * by - ay * bx) / chord                -- Pfeilhoehe des Bogens
  local tol = math.min(0.01 * r, 0.005 * chord, 0.05 * sag)        -- erlaubte Abweichung
  for _, t in ipairs({ 0.125, 0.25, 0.375, 0.625, 0.75, 0.875 }) do
    local qx, qy = at(t)
    if not qx or math.abs(math.sqrt((qx - cx) ^ 2 + (qy - cy) ^ 2) - r) > tol then return nil end
  end
  local sa = atan2(y0 - cy, x0 - cx)
  local ea = atan2(y3 - cy, x3 - cx)
  local am = atan2(my - cy, mx - cx)
  local tp = 2 * math.pi
  local ccw = (ea - sa) % tp
  local sw = (((am - sa) % tp) < ccw) and ccw or (ccw - tp)
  if math.abs(sw) > math.pi * 1.01 then return nil end      -- mehr als Halbkreis: lieber nicht
  return { cx = cx, cy = cy, r = r, px = mx, py = my, sa = sa, sw = sw, bez = true }
end

-- Kreis? Aus Boegen oder aus Bezier-Kurven (z. B. importierte Kreise): alle Punkte
-- gleich weit vom Mittelpunkt, Rahmen quadratisch, keine geraden Stuecke
-- Langloch (Rechteck mit runden Enden): geschlossen, Boegen mit gleichem Radius, die schmale
-- Seite = Durchmesser. Fuer die Reihenbemassung zaehlt es wie ein Loch (Mitte des Umrisses).
local function IsSlot(p, tol)
  if not p.closed then return false end
  local pw, ph = p.maxx - p.minx, p.maxy - p.miny
  local w, L = math.min(pw, ph), math.max(pw, ph)
  if w <= 2 * tol or L < 1.5 * w then return false end
  -- a) echte Boegen gleichen Radius, schmale Seite = Durchmesser
  if #p.arcs >= 2 then
    local r0, same = p.arcs[1].r, true
    for _, a in ipairs(p.arcs) do
      if not a.r or math.abs(a.r - r0) > math.max(tol, 0.02 * r0) then same = false end
    end
    if same and math.abs(w - 2 * r0) <= math.max(2 * tol, 0.03 * w) then return true end
  end
  -- b) Enden als Polygon angenaehert (z. B. aus anderen Gadgets): keine Ecke des Umrisses ist belegt,
  --    die Ecken sind "abgerundet"; dazu genug Punkte fuer eine Rundung
  local n, corner = 0, false
  local d = 0.1 * w                     -- Rundung bei 45 Grad liegt ~0.15*w vor der Ecke
  for _, c in ipairs(p.cmds) do
    local x, y
    if c[1] == "m" or c[1] == "l" then x, y = c[2], c[3] elseif c[1] == "c" then x, y = c[6], c[7] end
    if x then
      n = n + 1
      if (math.abs(x - p.minx) < d or math.abs(x - p.maxx) < d) and
         (math.abs(y - p.miny) < d or math.abs(y - p.maxy) < d) then corner = true end
    end
  end
  return (not corner) and n >= 8
end

local function IsCircle(p, tol)
  local pw, ph = p.maxx - p.minx, p.maxy - p.miny
  if not p.closed or pw <= tol or math.abs(pw - ph) >= 0.01 * pw then return false end
  if p.all_arcs then return true end
  for _, sg in ipairs(p.segs) do if sg then return false end end
  local cx, cy, r = (p.minx + p.maxx) / 2, (p.miny + p.maxy) / 2, pw / 2
  local n = 0
  for _, c in ipairs(p.cmds) do
    local x, y
    if c[1] == "m" or c[1] == "l" then x, y = c[2], c[3] elseif c[1] == "c" then x, y = c[6], c[7] end
    if x then
      n = n + 1
      if math.abs(math.sqrt((x - cx) ^ 2 + (y - cy) ^ 2) - r) > 0.015 * r then return false end
    end
  end
  return n >= 4
end

-- Kontur -> { cmds = {...}, arcs = {...}, closed, all_arcs, minx, miny, maxx, maxy }
local function ContourToPath(contour, seg_len)
  local p = { cmds = {}, arcs = {}, segs = {}, knots = {}, all_arcs = true, closed = contour.IsClosed,
              minx = math.huge, miny = math.huge, maxx = -math.huge, maxy = -math.huge }
  local cmds = p.cmds
  local first = true
  local pos = contour:GetHeadPosition()
  while pos ~= nil do
    local span
    span, pos = contour:GetNext(pos)
    local p1, p2 = span.StartPoint2D, span.EndPoint2D
    if first then
      cmds[#cmds + 1] = { "m", p1.X, p1.Y }
      p.knots[#p.knots + 1] = { p1.X, p1.Y }
      first = false
    end
    p.knots[#p.knots + 1] = { p2.X, p2.Y }          -- Knoten (Anfang/Ende jedes Stuecks)
    if span.IsArcType then
      local arc = CastSpanToArcSpan(span)
      for _, q in ipairs(ArcPoints(p1.X, p1.Y, p2.X, p2.Y, arc.Bulge, seg_len)) do
        cmds[#cmds + 1] = { "l", q[1], q[2] }
      end
      local ai = ArcInfo(p1.X, p1.Y, p2.X, p2.Y, arc.Bulge)
      if ai then p.arcs[#p.arcs + 1] = ai end
      p.segs[#p.segs + 1] = false                     -- kein gerades Stueck
    elseif span.IsBezierType then
      p.all_arcs = false
      local bez = CastSpanToBezierSpan(span)
      local c1, c2 = BezierControl(bez, 1), BezierControl(bez, 2)
      local pts = nil
      if not (c1 and c2) then pts = BezierSample(span, bez, 32) end
      -- Kurve, die in Wahrheit gerade ist (Kontrollpunkte auf der Verbindungslinie)?
      -- Dann wie eine Linie behandeln, damit sie bemasst wird und Ecken-Winkel bekommt.
      local function Straight()
        local dx, dy = p2.X - p1.X, p2.Y - p1.Y
        local len = math.sqrt(dx * dx + dy * dy)
        if len < 1e-9 then return false end
        local tol = seg_len * 0.05
        local function off(q) return math.abs((q[1] - p1.X) * dy - (q[2] - p1.Y) * dx) / len end
        if c1 and c2 then return off(c1) <= tol and off(c2) <= tol end
        if pts then
          for _, q in ipairs(pts) do if off(q) > tol then return false end end
          return true
        end
        return false
      end
      -- Kreisbogen aus Bezier (fuer Radius-Masse)
      local at = nil
      if c1 and c2 then
        at = function(t)
          local u = 1 - t
          local a, b, c, e = u * u * u, 3 * u * u * t, 3 * u * t * t, t * t * t
          return a * p1.X + b * c1[1] + c * c2[1] + e * p2.X, a * p1.Y + b * c1[2] + c * c2[2] + e * p2.Y
        end
      elseif pts and #pts >= 8 then
        at = function(t)
          local i = math.floor(t * #pts + 0.5)
          if i < 1 then return p1.X, p1.Y end
          return pts[i][1], pts[i][2]
        end
      end
      if Straight() then
        straight_bez = straight_bez + 1
        cmds[#cmds + 1] = { "l", p2.X, p2.Y }
        p.segs[#p.segs + 1] = { p1.X, p1.Y, p2.X, p2.Y }
      elseif c1 and c2 then
        p.segs[#p.segs + 1] = false
        cmds[#cmds + 1] = { "c", c1[1], c1[2], c2[1], c2[2], p2.X, p2.Y }
        local ai = BezierArcInfo(p1.X, p1.Y, p2.X, p2.Y, at)
        if ai then p.arcs[#p.arcs + 1] = ai end
      else
        p.segs[#p.segs + 1] = false
        if pts then
          for _, q in ipairs(pts) do cmds[#cmds + 1] = { "l", q[1], q[2] } end
          cmds[#cmds] = { "l", p2.X, p2.Y }
          local ai = at and BezierArcInfo(p1.X, p1.Y, p2.X, p2.Y, at)
          if ai then p.arcs[#p.arcs + 1] = ai end
        else
          bezier_fallback = bezier_fallback + 1    -- nichts lesbar -> Gerade
          BezierDiagnose(bez)
          cmds[#cmds + 1] = { "l", p2.X, p2.Y }
        end
      end
    else
      p.all_arcs = false
      cmds[#cmds + 1] = { "l", p2.X, p2.Y }
      p.segs[#p.segs + 1] = { p1.X, p1.Y, p2.X, p2.Y }
    end
  end
  if p.closed then cmds[#cmds + 1] = { "h" } end
  local function ext(x, y)
    if x < p.minx then p.minx = x end
    if x > p.maxx then p.maxx = x end
    if y < p.miny then p.miny = y end
    if y > p.maxy then p.maxy = y end
  end
  local lx, ly = 0, 0
  for _, cmd in ipairs(cmds) do
    if cmd[1] == "c" then          -- Bezier abtasten (Kontrollpunkte liegen ausserhalb)
      for i = 1, 20 do
        local t = i / 20
        local a, b, c, e = (1 - t) ^ 3, 3 * (1 - t) ^ 2 * t, 3 * (1 - t) * t * t, t ^ 3
        ext(a * lx + b * cmd[2] + c * cmd[4] + e * cmd[6],
            a * ly + b * cmd[3] + c * cmd[5] + e * cmd[7])
      end
      lx, ly = cmd[6], cmd[7]
    elseif cmd[1] ~= "h" then
      ext(cmd[2], cmd[3])
      lx, ly = cmd[2], cmd[3]
    end
  end
  return p
end

-- ------------------------------------------------------------------
-- Vektoren einsammeln (inkl. Gruppen)
-- ------------------------------------------------------------------
-- in_group: Kontur stammt aus einer Gruppe (z. B. in Kurven umgewandelter Text)
-- Seite (Sheet) eines Objekts, falls die API sie liefert (Name je nach Version)
local sheet_probe = nil          -- welche Eigenschaft funktioniert hat (fuer die Diagnose)
local sheet_obj_info = nil       -- Klassen-Info eines Objekts, falls keine funktioniert
local known_sheets = {}          -- Seiten des Jobs { {id=..., key="...", name="..."}, ... }
local sheet_mgr = nil            -- job.SheetManager (fuer Seitennamen)

-- Beliebigen Wert (auch Vectric-Objekte wie Sheet-Ids) sicher in Text umwandeln
local function SafeStr(v)
  local t = type(v)
  if t == "string" then return v end
  if t == "number" or t == "boolean" then return tostring(v) end
  if v == nil then return nil end
  for _, k in ipairs({ "RawString", "String", "Text", "AsString" }) do
    local ok, s = pcall(function() return v[k] end)
    if ok and type(s) == "function" then ok, s = pcall(s, v) end
    if ok and type(s) == "string" and s ~= "" then return s end
  end
  local ok, s = pcall(tostring, v)
  if ok and type(s) == "string" and not s:match("^userdata") then return s end
  return nil
end

-- Seiten-Wert -> einheitlicher Schluessel (Text); vergleicht auch mit den Ids des Jobs
local function SheetKey(v)
  if v == nil then return nil end
  local s = SafeStr(v)
  if s then return s end
  -- Vectric-Ids lassen sich nicht in Text wandeln -> ueber den Seitennamen zuordnen
  if sheet_mgr then
    local ok, name = pcall(function() return sheet_mgr:GetSheetName(v) end)
    if ok and type(name) == "string" and name ~= "" then return "n:" .. name end
  end
  for _, sh in ipairs(known_sheets) do
    local ok, eq = pcall(function() return v == sh.id end)
    if ok and eq then return sh.key end
  end
  return "?"
end

local function ObjSheet(obj)
  for _, key in ipairs({ "SheetIndex", "SheetId", "Sheet", "GetSheetIndex", "GetSheetId" }) do
    local ok, v = pcall(function() return obj[key] end)
    if ok and type(v) == "function" then ok, v = pcall(v, obj) end
    if ok and v ~= nil and type(v) ~= "function" then
      sheet_probe = key
      return SheetKey(v)
    end
  end
  if sheet_obj_info == nil and type(class_info) == "function" then
    local ok, ci = pcall(class_info, obj)
    if ok and ci then
      local m = {}
      if type(ci.methods) == "table" then for k in pairs(ci.methods) do m[#m + 1] = tostring(k) end end
      if type(ci.attributes) == "table" then for _, v in pairs(ci.attributes) do m[#m + 1] = tostring(v) end end
      table.sort(m)
      sheet_obj_info = tostring(ci.name) .. ": " .. table.concat(m, ", ")
    end
  end
  return nil
end

-- Layerfarbe setzen (nur beim Neuanlegen; danach in VCarve frei aenderbar).
-- Je nach API-Version 0..1 oder 0..255 -> pruefen, ob die Farbe angekommen ist.
local function SetLayerColour(layer, r, g, b)
  local function close()
    local c = LayerColour(layer)
    return c and math.abs(c[1] - r) < 0.05 and math.abs(c[2] - g) < 0.05 and math.abs(c[3] - b) < 0.05
  end
  for _, m in ipairs({ "SetColor", "SetColour" }) do
    if pcall(function() layer[m](layer, r, g, b) end) and close() then return true end
    if pcall(function() layer[m](layer, r * 255, g * 255, b * 255) end) and close() then return true end
  end
  return false
end

local function AddObject(obj, contours, in_group, sheet, color)
  if sheet == nil then sheet = ObjSheet(obj) end
  local ok, contour = pcall(function() return obj:GetContour() end)
  if ok and contour ~= nil then
    contours[#contours + 1] = { contour = contour, in_group = in_group or false, sheet = sheet, color = color }
    return
  end
  local gok, group = pcall(function() return CastCadObjectToCadObjectGroup(obj) end)
  if gok and group ~= nil then
    local gid = in_group or {}               -- Kennung der obersten Gruppe (gleich fuer alle Kinder)
    local iok = pcall(function()
      local pos = group:GetHeadPosition()
      while pos ~= nil do
        local child
        child, pos = group:GetNext(pos)
        AddObject(child, contours, gid, sheet, color)
      end
    end)
    if iok then return end
  end
  skipped = skipped + 1
  -- Vectric-Bemassungen erkennen: sie geben ueber die Gadget-Schnittstelle nur ihren
  -- Umriss heraus, keine Punkte und keinen Masstext
  local cok, cname = pcall(function() return obj.ClassName end)
  if cok and type(cname) == "string" and cname:find("Dimension") then
    skipped = skipped - 1                          -- wird als Mass uebernommen
    vdims[#vdims + 1] = { obj = obj, sheet = sheet }
  end
end

local function NormName(s)
  s = tostring(s or ""):lower():gsub("\195\159", "ss")
  return (s:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function LayerName(layer)
  -- Name je nach API-Version als Eigenschaft oder Methode
  for _, key in ipairs({ "Name", "GetName", "LayerName" }) do
    local ok, n = pcall(function() return layer[key] end)
    if ok and type(n) == "function" then ok, n = pcall(n, layer) end
    if ok and type(n) == "string" and n ~= "" then return n end
  end
  return ""
end

-- Anfangs- und Endpunkt einer Kontur (ueber die Spans, wie beim Zeichnen)
local function ContourEnds(contour)
  local ok, a, b = pcall(function()
    local pos = contour:GetHeadPosition()
    local first, last
    while pos ~= nil do
      local span
      span, pos = contour:GetNext(pos)
      if not first then first = span.StartPoint2D end
      last = span.EndPoint2D
    end
    return first, last
  end)
  if ok and a and b then return a.X, a.Y, b.X, b.Y end
  return nil
end

-- Alle Eckpunkte einer Kontur (Start + Endpunkt jedes Spans)
local function ContourPoints(contour)
  local ok, pts = pcall(function()
    local list = {}
    local pos = contour:GetHeadPosition()
    while pos ~= nil do
      local span
      span, pos = contour:GetNext(pos)
      if #list == 0 then list[1] = { span.StartPoint2D.X, span.StartPoint2D.Y } end
      list[#list + 1] = { span.EndPoint2D.X, span.EndPoint2D.Y }
    end
    return list
  end)
  if ok then return pts end
  return {}
end

-- Hilfslinien auf dem Bemassungs-Layer:
--   Linie mit 2 Punkten       -> Laengenmass  { x1,y1,x2,y2 }
--   Linie mit 3 Punkten (V)   -> Winkelmass   { ax,ay,bx,by, angle = true, vx, vy }
--                                (mittlerer Punkt = Scheitel des Winkels)
local function ContoursToDimLines(list)
  local lines = {}
  for _, c in ipairs(list) do
    if not c.contour.IsClosed then
      local pts = ContourPoints(c.contour)
      if #pts == 3 then
        lines[#lines + 1] = { pts[1][1], pts[1][2], pts[3][1], pts[3][2],
                              angle = true, vx = pts[2][1], vy = pts[2][2], sheet = c.sheet }
      elseif #pts >= 2 then
        lines[#lines + 1] = { pts[1][1], pts[1][2], pts[#pts][1], pts[#pts][2], sheet = c.sheet }
      end
    end
  end
  return lines
end


-- ------------------------------------------------------------------
-- Vectric-Bemassungen fuer das PDF in Masslinien umrechnen (nur im Speicher,
-- an der Zeichnung in VCarve wird nichts geaendert).
-- VCarve gibt von einer Bemassung nur den Umriss-Rahmen heraus. Daraus wird eine
-- waagrechte bzw. senkrechte Masslinie abgeleitet, deren Enden auf das Bauteil fangen.
-- Schraege oder unsichere Bemassungen werden ausgelassen.
-- ------------------------------------------------------------------
-- Individuelle Bemassung (Hilfslinien auf eigenem Layer) ist ausgebaut,
-- gesichert im Branch "individ_bem". Ohne Layernamen werden keine Hilfslinien gelesen.
local PDF_DIM_LAYER = ""
local custom_dims = false
local snap_verts = nil              -- Fangpunkte aller Vektoren (einmal je Lauf)
local snap_segs = nil               -- gerade Stuecke aller Vektoren (fuer schmale Masse)
local snap_arcs = nil               -- Kreisboegen aller Vektoren (fuer Radius-Masse)
local snap_knots = nil              -- Knoten aller Vektoren (Ecken, Bogen-Enden) fuer schraege Masse
local snap_corners = nil            -- echte Ecken des Umrisses je geschlossenem Vektor (fuer Diagonalmasse)

local function SnapVerts(job, in_mm)
  if snap_verts then return snap_verts end
  snap_verts, snap_segs, snap_arcs, snap_knots = {}, {}, {}, {}
  snap_corners = {}
  pcall(function()
    local lm = job.LayerManager
    local lpos = lm:GetHeadPosition()
    while lpos ~= nil do
      local layer
      layer, lpos = lm:GetNext(lpos)
      if PDF_DIM_LAYER == "" or NormName(LayerName(layer)) ~= NormName(PDF_DIM_LAYER) then
        local stack = {}
        local pos = layer:GetHeadPosition()
        while pos ~= nil do
          local obj
          obj, pos = layer:GetNext(pos)
          stack[#stack + 1] = obj
        end
        while #stack > 0 do
          local obj = table.remove(stack)
          local ok, c = pcall(function() return obj:GetContour() end)
          if ok and c ~= nil then
            pcall(function()
              -- Punkte entlang des Vektors (auch auf Boegen, z. B. Kreis-Tangentenpunkte)
              local p = ContourToPath(c, in_mm and 1.0 or 0.04)
              local sx, sy, lx, ly
              for _, cmd in ipairs(p.cmds) do
                if cmd[1] == "m" or cmd[1] == "l" then snap_verts[#snap_verts + 1] = { cmd[2], cmd[3] }
                elseif cmd[1] == "c" then snap_verts[#snap_verts + 1] = { cmd[6], cmd[7] } end
                if cmd[1] == "m" then sx, sy, lx, ly = cmd[2], cmd[3], cmd[2], cmd[3]
                elseif cmd[1] == "l" then snap_segs[#snap_segs + 1] = { lx, ly, cmd[2], cmd[3] }; lx, ly = cmd[2], cmd[3]
                elseif cmd[1] == "c" then snap_segs[#snap_segs + 1] = { lx, ly, cmd[6], cmd[7] }; lx, ly = cmd[6], cmd[7]
                elseif cmd[1] == "h" and sx then snap_segs[#snap_segs + 1] = { lx, ly, sx, sy } end
              end
              for _, k in ipairs(p.knots) do snap_knots[#snap_knots + 1] = k end
              -- Ecken des Rahmens dieses Vektors, an denen wirklich ein Knoten liegt
              if p.closed then
                local e = 1e-6 * math.max(1, p.maxx - p.minx, p.maxy - p.miny)
                for _, c in ipairs({ { p.minx, p.miny }, { p.maxx, p.miny }, { p.minx, p.maxy }, { p.maxx, p.maxy } }) do
                  for _, k in ipairs(p.knots) do
                    if math.abs(k[1] - c[1]) <= e and math.abs(k[2] - c[2]) <= e then
                      snap_corners[#snap_corners + 1] = { c[1], c[2] }; break
                    end
                  end
                end
              end
              -- Kreisboegen: genaue Extrempunkte (0/90/180/270 Grad) als Fangpunkte
              for _, a in ipairs(p.arcs) do
                snap_arcs[#snap_arcs + 1] = a
                -- nur bei echten Boegen: Bezier-Kreise haben ihre Scheitel schon als Knoten,
                -- der angenaeherte Mittelpunkt waere minimal ungenau (z. B. 11.999 statt 12.000)
                for k = 0, (a.bez and -1 or 3) do
                  local ang = k * math.pi / 2
                  local t = (a.sw >= 0) and ((ang - a.sa) % (2 * math.pi)) or ((a.sa - ang) % (2 * math.pi))
                  if t <= math.abs(a.sw) + 1e-9 then
                    snap_verts[#snap_verts + 1] = { a.cx + a.r * math.cos(ang), a.cy + a.r * math.sin(ang) }
                  end
                end
              end
            end)
          else
            pcall(function()
              local g = CastCadObjectToCadObjectGroup(obj)
              if g then
                local gp = g:GetHeadPosition()
                while gp ~= nil do
                  local ch
                  ch, gp = g:GetNext(gp)
                  stack[#stack + 1] = ch
                end
              end
            end)
          end
        end
      end
    end
  end)
  return snap_verts
end

local function VectricDimLine(job, obj, in_mm, known_k)
  local verts = SnapVerts(job, in_mm)
  local tol = in_mm and 1.0 or 0.04                -- Fangbereich
  local okb, box = pcall(function() return obj:GetBoundingBox() end)
  if not okb or box == nil then return nil end
  local x0, y0, x1, y1 = box.MinX, box.MinY, box.MaxX, box.MaxY
  local w, h = x1 - x0, y1 - y0
  local okc, cname = pcall(function() return obj.ClassName end)
  cname = (okc and type(cname) == "string") and cname or ""
  -- Winkelmass: Ecke (Scheitel) mit zwei geraden Schenkeln suchen, deren Masbogen genau in den
  -- Rahmen passt (der Rahmen = Bogen + Zahl; der Bogen beruehrt mindestens 2 Rahmenkanten)
  if cname:find("Angle") then
    local tb = math.max(2 * tol, 0.03 * math.max(w, h))
    local ex = 3 * math.max(w, h)
    -- Scheitel: Punkte, an denen mindestens zwei gerade Stuecke enden
    local nodes, list = {}, {}
    local function key(x, y) return math.floor(x / tol + 0.5) .. ":" .. math.floor(y / tol + 0.5) end
    for _, sg in ipairs(snap_segs or {}) do
      local L = math.sqrt((sg[3] - sg[1]) ^ 2 + (sg[4] - sg[2]) ^ 2)
      if L > 3 * tol then                          -- keine Bogen-Abtaststuecke
        for _, e in ipairs({ { sg[1], sg[2], sg[3], sg[4] }, { sg[3], sg[4], sg[1], sg[2] } }) do
          if e[1] > x0 - ex and e[1] < x1 + ex and e[2] > y0 - ex and e[2] < y1 + ex then
            local k = key(e[1], e[2])
            local n = nodes[k]
            if not n then n = { x = e[1], y = e[2], legs = {} }; nodes[k] = n; list[#list + 1] = n end
            n.legs[#n.legs + 1] = { atan2(e[4] - e[2], e[3] - e[1]), L, e[3], e[4] }
          end
        end
      end
    end
    local best, bcount, bres = nil, 1, math.huge
    local tp = 2 * math.pi
    for _, n in ipairs(list) do
      for i = 1, #n.legs do
        for j = 1, #n.legs do
          local A, B = n.legs[i], n.legs[j]
          local sw = (B[1] - A[1]) % tp                  -- gegen den Uhrzeigersinn von Schenkel A nach B
          if i ~= j and sw > 0.01 and sw < tp - 0.01 then
            -- Rahmen des Einheitsbogens (Enden + 0/90/180/270 Grad im Bogen)
            local ux0, uy0, ux1, uy1 = math.huge, math.huge, -math.huge, -math.huge
            local function add(a)
              local c, s2 = math.cos(a), math.sin(a)
              ux0, ux1 = math.min(ux0, c), math.max(ux1, c)
              uy0, uy1 = math.min(uy0, s2), math.max(uy1, s2)
            end
            add(A[1]); add(A[1] + sw)
            for k = 0, 3 do
              local q = k * math.pi / 2
              if (q - A[1]) % tp <= sw then add(q) end
            end
            for _, withV in ipairs({ false, true }) do
              local vx0, vy0, vx1, vy1 = ux0, uy0, ux1, uy1
              if withV then vx0, vy0, vx1, vy1 = math.min(vx0, 0), math.min(vy0, 0), math.max(vx1, 0), math.max(vy1, 0) end
              local rs = {}
              if vx0 < -1e-6 then rs[#rs + 1] = (n.x - x0) / -vx0 end
              if vx1 > 1e-6 then rs[#rs + 1] = (x1 - n.x) / vx1 end
              if vy0 < -1e-6 then rs[#rs + 1] = (n.y - y0) / -vy0 end
              if vy1 > 1e-6 then rs[#rs + 1] = (y1 - n.y) / vy1 end
              for _, r in ipairs(rs) do
                if r > tb then
                  local ax0, ay0, ax1, ay1 = n.x + r * vx0, n.y + r * vy0, n.x + r * vx1, n.y + r * vy1
                  if ax0 > x0 - tb and ay0 > y0 - tb and ax1 < x1 + tb and ay1 < y1 + tb then
                    local cnt, res = 0, 0
                    for _, dd in ipairs({ math.abs(ax0 - x0), math.abs(ay0 - y0), math.abs(ax1 - x1), math.abs(ay1 - y1) }) do
                      if dd < tb then cnt = cnt + 1; res = res + dd end
                    end
                    if cnt > bcount or (cnt == bcount and res < bres) then
                      bcount, bres = cnt, res
                      best = { A[3], A[4], B[3], B[4], angle = true, vx = n.x, vy = n.y,
                               vsa = A[1], vsw = sw, vr = r }
                    end
                  end
                end
              end
            end
          end
        end
      end
    end
    return best
  end
  -- Radius-Mass (kein lineares Mass): eine Rahmenecke = Pfeilspitze auf einem Kreisbogen
  if cname ~= "" and not cname:find("Linear") then
    local tb = math.max(2 * tol, 0.04 * math.max(w, h))
    local best, bd = nil, tb
    for _, a in ipairs(snap_arcs or {}) do
      for _, c in ipairs({ { x0, y0 }, { x1, y0 }, { x0, y1 }, { x1, y1 } }) do
        local dd = math.abs(math.sqrt((c[1] - a.cx) ^ 2 + (c[2] - a.cy) ^ 2) - a.r)
        if dd < bd then best, bd = { a = a, x = c[1], y = c[2] }, dd end
      end
    end
    if not best then
      -- Radiuslinie senkrecht/waagrecht vom Mittelpunkt, Zahl daneben: die Pfeilspitze liegt
      -- dann nicht in einer Rahmenecke, sondern mitten auf einer Rahmenkante (Scheitel des Kreises)
      local tp = 2 * math.pi
      for _, a in ipairs(snap_arcs or {}) do
        if a.cx > x0 - tb and a.cx < x1 + tb and a.cy > y0 - tb and a.cy < y1 + tb then
          for k = 0, 3 do
            local ang = k * math.pi / 2
            local t = (a.sw >= 0) and ((ang - a.sa) % tp) or ((a.sa - ang) % tp)
            if t > tp - 1e-6 then t = 0 end
            if t <= math.abs(a.sw) + 1e-6 then
              local qx, qy = a.cx + a.r * math.cos(ang), a.cy + a.r * math.sin(ang)
              if qx > x0 - tb and qx < x1 + tb and qy > y0 - tb and qy < y1 + tb then
                local dd = math.min(math.abs(qx - x0), math.abs(qx - x1), math.abs(qy - y0), math.abs(qy - y1))
                if dd < bd then best, bd = { a = a, x = qx, y = qy }, dd end
              end
            end
          end
        end
      end
    end
    if best then
      local a = best.a
      local ang = atan2(best.y - a.cy, best.x - a.cx)
      local px, py = a.cx + a.r * math.cos(ang), a.cy + a.r * math.sin(ang)
      -- innenliegend (Linie vom Mittelpunkt): Rahmen umfasst den Mittelpunkt
      local inside = a.cx > x0 - tb and a.cx < x1 + tb and a.cy > y0 - tb and a.cy < y1 + tb
      -- Radius und Durchmesser sind in VCarve dieselbe Klasse (vcCadArcDimensioningObject) und
      -- geben keine Eigenschaften heraus -> immer als Radius ("R ...") ausgeben
      local diam = false
      return { a.cx, a.cy, px, py, radius = true, inside = inside, diam = diam,
               cx = a.cx, cy = a.cy, r = a.r, px = px, py = py }
    end
    return nil
  end
  local function Snap(v, ax, lo, hi)
    -- Punkt auf Hoehe v; bei mehreren den naechsten am Rahmen (Hilfslinie fuehrt dorthin),
    -- nicht einen gleich hohen Punkt an einem anderen Teil
    local clo, chi = (ax == 1) and y0 or x0, (ax == 1) and y1 or x1
    local best, bs, other = v, math.huge, nil
    for _, q in ipairs(verts) do
      local o = q[3 - ax]
      local dd = math.abs(q[ax] - v)
      if o >= lo and o <= hi and dd < tol then
        local cd = (o < clo and clo - o) or (o > chi and o - chi) or 0
        local sc = dd + 0.001 * cd        -- genauester Treffer (z. B. Kreis-Scheitel), bei Gleichstand der naechste
        -- Hilfslinie reicht bis knapp an den Messpunkt; weit entfernte Punkte -> Rueckfall 3)
        if cd <= math.max(3 * tol, 0.15 * (chi - clo)) and sc < bs then best, bs, other = q[ax], sc, o end
      end
    end
    return best, other
  end
  -- Gerade quer durch den Rahmen: wo schneidet sie Kanten (nur Kanten quer zur Messrichtung)
  local function CutsAt(hz, c, lo, hi)
    local cuts = {}
    for _, sg in ipairs(snap_segs or {}) do
      local a1, b1, a2, b2
      if hz then a1, b1, a2, b2 = sg[1], sg[2], sg[3], sg[4] else a1, b1, a2, b2 = sg[2], sg[1], sg[4], sg[3] end
      if (b1 - c) * (b2 - c) <= 0 and math.abs(b2 - b1) > 1e-9 and math.abs(a2 - a1) <= 0.2 * math.abs(b2 - b1) then
        local a = a1 + (a2 - a1) * (c - b1) / (b2 - b1)
        if a >= lo and a <= hi then cuts[#cuts + 1] = a end
      end
    end
    return cuts
  end
  -- 0) Mass innerhalb des Bauteils (ohne Hilfslinien): Pfeilspitzen sitzen genau auf zwei Kanten,
  --    die Zahl steht mittig auf der Masslinie -> Linie durch die Rahmenmitte
  for _, hz in ipairs({ w >= h, w < h }) do
    local lo, hi = hz and x0 or y0, hz and x1 or y1
    local c = hz and (y0 + y1) / 2 or (x0 + x1) / 2
    if hi - lo > 2 * tol then
      local at_lo, at_hi = false, false
      for _, a in ipairs(CutsAt(hz, c, lo - tol, hi + tol)) do
        if math.abs(a - lo) < tol then at_lo = true end
        if math.abs(a - hi) < tol then at_hi = true end
      end
      if at_lo and at_hi then
        if hz then return { x0, c, x1, c } else return { c, y0, c, y1 } end
      end
    end
  end
  local hx0, ho0 = Snap(x0, 1, y0 - 2 * h, y1 + 2 * h)
  local hx1, ho1 = Snap(x1, 1, y0 - 2 * h, y1 + 2 * h)
  local vy0, vo0 = Snap(y0, 2, x0 - 2 * w, x1 + 2 * w)
  local vy1, vo1 = Snap(y1, 2, x0 - 2 * w, x1 + 2 * w)
  local hs = (ho0 and 1 or 0) + (ho1 and 1 or 0)
  local vs = (vo0 and 1 or 0) + (vo1 and 1 or 0)
  local horiz
  if hs ~= vs then horiz = hs > vs else horiz = w >= h end
  if (horiz and hs < 2) or (not horiz and vs < 2) then
    -- Schmales Mass (Pfeile aussen, Zahl daneben), z. B. Nutbreite: Die Masslinie liegt quer
    -- zwischen zwei Kanten. Eine Linie quer durch den Rahmen schneidet die Kanten ("cuts").
    -- Die Pfeile ragen auf beiden Seiten gleich weit (k) ueber die Kanten hinaus; steht die
    -- Zahl in Messrichtung daneben, ist nur eine Seite um k ueberstehend (k aus anderen Massen).
    local function Cuts(hz, c, lo, hi)
      local cuts = {}
      for _, sg in ipairs(snap_segs or {}) do
        local a1, b1, a2, b2                        -- a = Messrichtung, b = quer
        if hz then a1, b1, a2, b2 = sg[1], sg[2], sg[3], sg[4] else a1, b1, a2, b2 = sg[2], sg[1], sg[4], sg[3] end
        -- nur Kanten quer zur Messrichtung (fast senkrecht dazu), keine schraegen
        if (b1 - c) * (b2 - c) <= 0 and math.abs(b2 - b1) > 1e-9 and math.abs(a2 - a1) <= 0.2 * math.abs(b2 - b1) then
          local a = a1 + (a2 - a1) * (c - b1) / (b2 - b1)
          if a > lo and a < hi then
            local dup = false
            for _, q in ipairs(cuts) do if math.abs(q - a) < tol * 0.1 then dup = true end end
            if not dup then cuts[#cuts + 1] = a end
          end
        end
      end
      table.sort(cuts)
      return cuts
    end
    local eps = tol * 0.3
    local function Make(hz, ca, cb, c, lo2, hi2, side)
      -- Lage quer: bei Zahl seitlich die Rahmenkante, an der beide Kanten wirklich vorhanden sind
      if side then
        local function has(cc)
          local n = 0
          for _, q in ipairs(Cuts(hz, cc, (hz and x0 or y0), (hz and x1 or y1))) do
            if math.abs(q - ca) < eps or math.abs(q - cb) < eps then n = n + 1 end
          end
          return n >= 2
        end
        local m = 0.03 * (hi2 - lo2)
        if has(hi2 - m) and not has(lo2 + m) then c = hi2 - m
        elseif has(lo2 + m) and not has(hi2 - m) then c = lo2 + m end
      end
      if hz then return { ca, c, cb, c } else return { c, ca, c, cb } end
    end
    -- 1) Zahl seitlich: Ueberstand auf beiden Seiten gleich
    for _, hz in ipairs({ true, false }) do
      local lo, hi = hz and x0 or y0, hz and x1 or y1
      local qlo, qhi = hz and y0 or x0, hz and y1 or x1
      local cuts = Cuts(hz, (qlo + qhi) / 2, lo, hi)
      for i = 1, #cuts - 1 do
        local d1, d2 = cuts[i] - lo, hi - cuts[i + 1]
        if d1 > eps and math.abs(d1 - d2) < eps then
          return Make(hz, cuts[i], cuts[i + 1], (qlo + qhi) / 2, qlo, qhi, true), d1
        end
      end
    end
    -- 2) Zahl in Messrichtung daneben: eine Seite steht um k ueber (k aus anderen Massen)
    if known_k then
      for _, hz in ipairs({ true, false }) do
        local lo, hi = hz and x0 or y0, hz and x1 or y1
        local qlo, qhi = hz and y0 or x0, hz and y1 or x1
        local c = (qlo + qhi) / 2
        local cuts = Cuts(hz, c, lo, hi)
        for i = 1, #cuts do
          if i < #cuts and math.abs(cuts[i] - lo - known_k) < eps then
            return Make(hz, cuts[i], cuts[i + 1], c), nil
          end
          if i > 1 and math.abs(hi - cuts[i] - known_k) < eps then
            return Make(hz, cuts[i - 1], cuts[i], c), nil
          end
        end
      end
    end
    -- 3c) Diagonale von Ecke zu Ecke eines Teils (z. B. Diagonalmass eines Deckels): Messpunkte sind echte
    --     Ecken eines Umrisses nahe zwei gegenueberliegenden Rahmenecken. Welche der beiden Diagonalen:
    --     Vectric versetzt die Masslinie nur senkrecht zur Messrichtung -> die Rahmenmitte liegt
    --     gegenueber der Strecke nur quer verschoben (Verschiebung laengs der Strecke ~ 0).
    do
      local m = math.max(4 * tol, 0.04 * math.max(w, h))
      if w > 3 * m and h > 3 * m and snap_corners and #snap_corners > 0 then
        local function near(cx, cy)
          local out = {}
          for _, q in ipairs(snap_corners) do
            if math.abs(q[1] - cx) <= m and math.abs(q[2] - cy) <= m then out[#out + 1] = q end
          end
          return out
        end
        local bcx, bcy = (x0 + x1) / 2, (y0 + y1) / 2
        local pick, ps = nil, math.huge
        for _, c in ipairs({ { x0, y1, x1, y0 }, { x0, y0, x1, y1 } }) do
          for _, a in ipairs(near(c[1], c[2])) do
            for _, b in ipairs(near(c[3], c[4])) do
              local ux, uy = b[1] - a[1], b[2] - a[2]
              local L = math.sqrt(ux * ux + uy * uy)
              if L > 3 * m then
                local sx, sy = bcx - (a[1] + b[1]) / 2, bcy - (a[2] + b[2]) / 2
                local along = math.abs(sx * ux + sy * uy) / L
                local across = math.abs(sx * uy - sy * ux) / L
                local sc = along + 0.05 * across
                if sc < ps then pick, ps = { a, b }, sc end
              end
            end
          end
        end
        if pick and ps < m then
          local a, b = pick[1], pick[2]
          return { a[1], a[2], b[1], b[2], p1 = { a[1], a[2] }, p2 = { b[1], b[2] }, diag = true }
        end
      end
    end
    -- 3a) schraeges (paralleles) Mass: Messpunkte P1, P2 am Bauteil; die Hilfslinien laufen senkrecht
    --     zu P1-P2 von Abstand g (Luecke zum Bauteil) bis D (knapp ueber der Masslinie). Der Rahmen
    --     ist der Umriss dieser beiden Hilfslinien -> g und D aus x und y getrennt berechnen, muessen passen.
    do
      local tb = math.max(2 * tol, 0.03 * math.max(w, h))
      local ex = 0.3 * math.max(w, h)
      local function Fit(pts)
      local cand = {}
      for _, q in ipairs(pts) do
        if q[1] > x0 - ex and q[1] < x1 + ex and q[2] > y0 - ex and q[2] < y1 + ex and #cand < 150 then
          cand[#cand + 1] = q
        end
      end
      local best, berr = nil, 2 * tb
      for i = 1, #cand do
        for j = i + 1, #cand do
          local P1, P2 = cand[i], cand[j]
          local ux, uy = P2[1] - P1[1], P2[2] - P1[2]
          local L = math.sqrt(ux * ux + uy * uy)
          if L > 3 * tb and math.abs(ux) > 0.05 * L and math.abs(uy) > 0.05 * L then
            for _, sg in ipairs({ 1, -1 }) do
              local nx, ny = -uy / L * sg, ux / L * sg
              local function GD(p1, p2, n, lo, hi)
                if n > 0 then return (lo - math.min(p1, p2)) / n, (hi - math.max(p1, p2)) / n end
                return (hi - math.max(p1, p2)) / n, (lo - math.min(p1, p2)) / n
              end
              local gx, dx = GD(P1[1], P2[1], nx, x0, x1)
              local gy, dy = GD(P1[2], P2[2], ny, y0, y1)
              local g, D = (gx + gy) / 2, (dx + dy) / 2
              local err = math.abs(gx - gy) + math.abs(dx - dy)
              if err < berr and g > -tb and D > g + 2 * tb and g < 0.6 * D then
                local k = D - 0.08 * (D - g)            -- Masslinie knapp innerhalb der Hilfslinien-Enden
                best = { P1[1] + nx * k, P1[2] + ny * k, P2[1] + nx * k, P2[2] + ny * k,
                         p1 = { P1[1], P1[2] }, p2 = { P2[1], P2[2] } }
                berr = err
              end
            end
          end
        end
      end
      return best
      end
      -- zuerst nur Knoten (Ecken, Bogen-Enden): Vectric misst meist dazwischen;
      -- sonst wuerde ein Punkt mitten auf einem Bogen faelschlich passen
      local best = Fit(snap_knots or {}) or Fit(verts)
      if best then return best end
    end
    -- 3) kurze Hilfslinien (Fangpunkt weit weg vom Rahmen): naechsten Punkt genau auf der
    --    Hoehe der Rahmenenden suchen, beide Punkte muessen auf derselben Seite liegen
    --    Auch kurze Masse (z. B. Massketten bei kleiner Masschrift): erlaubt, wenn beide Messpunkte
    --    genau auf den Rahmenkanten liegen und nicht weiter als etwa eine Rahmenhoehe entfernt sind.
    for _, hz in ipairs({ w >= h, w < h }) do
      local len, cross = hz and w or h, hz and h or w
      local ax = hz and 1 or 2
      local clo, chi = hz and y0 or x0, hz and y1 or x1
      -- liefert den Fangpunkt: Lage quer (o), Abstand zum Rahmen und Lage in Messrichtung (a).
      -- Gemessen wird bis zum Fangpunkt, nicht bis zur Rahmenkante: der Rahmen ist durch die
      -- Strichstaerke der Hilfslinien etwas breiter (z. B. 161,56 statt 161,49).
      local function Far(v)
        local best, bd, ba = nil, math.huge, v
        for _, q in ipairs(verts) do
          if math.abs(q[ax] - v) < tol then
            local o = q[3 - ax]
            local d = (o < clo and clo - o) or (o > chi and o - chi) or 0
            if d < bd - 1e-9 or (math.abs(d - bd) <= 1e-9 and math.abs(q[ax] - v) < math.abs(ba - v)) then
              best, bd, ba = o, d, q[ax]
            end
          end
        end
        if math.abs(ba - v) > 0.3 * tol then ba = v end   -- nur kleine Korrektur, sonst Rahmenkante
        return best, bd, ba
      end
      local o0, d0, a0 = Far(hz and x0 or y0)
      local o1, d1, a1 = Far(hz and x1 or y1)
      local near_ok = o0 and o1 and math.max(d0, d1) <= math.max(6 * tol, 1.2 * cross)
      if o0 and o1 and (len > 2 * cross or near_ok) and
         not ((o0 < clo and o1 > chi) or (o0 > chi and o1 < clo)) then
        local om = (o0 + o1) / 2
        local c = (math.abs(chi - om) > math.abs(clo - om)) and (chi - 0.08 * cross) or (clo + 0.08 * cross)
        if hz then return { a0, c, a1, c, p1 = { a0, o0 }, p2 = { a1, o1 } } end
        return { c, a0, c, a1, p1 = { o0, a0 }, p2 = { o1, a1 } }
      end
    end
    -- 3d) kurzes Mass mit Pfeilen innen, Zahl in Messrichtung hinter einem Ende (z. B. "13.0" ueber einem
    --     senkrechten Mass): ein Messpunkt liegt genau auf der Rahmenkante, der andere im Rahmen; auf der
    --     anderen Seite steht nur die Zahl ueber. Beide Punkte auf gleicher Hoehe knapp neben dem Rahmen.
    for _, hz in ipairs({ w >= h, w < h }) do
      local ax = hz and 1 or 2
      local lo, hi = hz and x0 or y0, hz and x1 or y1
      local clo, chi = hz and y0 or x0, hz and y1 or x1
      local maxgap = math.max(6 * tol, 1.2 * (chi - clo))
      local best, bscore = nil, math.huge
      for _, p in ipairs(verts) do
        local pa, pc = p[ax], p[3 - ax]
        local dc = (pc < clo and clo - pc) or (pc > chi and pc - chi) or nil
        local at_lo, at_hi = math.abs(pa - lo) < 0.05 * tol, math.abs(pa - hi) < 0.05 * tol
        if dc and dc <= maxgap and (at_lo or at_hi) then
          for _, q in ipairs(verts) do
            local qa, qc = q[ax], q[3 - ax]
            if math.abs(qc - pc) < 0.5 * tol then
              local inside = at_lo and (qa > lo + 3 * tol and qa < hi - 1.5 * tol)
                          or at_hi and (qa < hi - 3 * tol and qa > lo + 1.5 * tol)
              if inside then
                local a1, a2 = math.min(pa, qa), math.max(pa, qa)
                local sc = dc + 0.01 * (a2 - a1)
                if sc < bscore then
                  bscore = sc
                  local c = (clo + chi) / 2
                  if hz then best = { a1, c, a2, c, p1 = { a1, pc }, p2 = { a2, pc } }
                  else best = { c, a1, c, a2, p1 = { pc, a1 }, p2 = { pc, a2 } } end
                end
              end
            end
          end
        end
      end
      if best then return best end
    end
    -- 3b) schmales Mass ohne bekannten Pfeilueberstand: zwei Punkte auf gleicher Hoehe knapp
    --     ausserhalb des Rahmens, innerhalb seiner Breite; links und rechts stehen die Pfeile ueber
    --     (auf einer Seite zusaetzlich die Zahl)
    for _, hz in ipairs({ w >= h, w < h }) do
      local ax = hz and 1 or 2
      local lo, hi = hz and x0 or y0, hz and x1 or y1
      local clo, chi = hz and y0 or x0, hz and y1 or x1
      local cross = chi - clo
      local maxgap = math.max(6 * tol, 1.2 * cross)
      local best, bscore = nil, math.huge
      for _, p in ipairs(verts) do
        local pa, pc = p[ax], p[3 - ax]
        local dc = (pc < clo and clo - pc) or (pc > chi and pc - chi) or nil
        if dc and dc <= maxgap and pa > lo + 1.5 * tol and pa < hi - 1.5 * tol then
          for _, q in ipairs(verts) do
            local qa, qc = q[ax], q[3 - ax]
            if qa > pa + tol and qa < hi - 1.5 * tol and math.abs(qc - pc) < 0.5 * tol then
              local k1, k2 = pa - lo, hi - qa
              local sym = math.abs(k1 - k2)
              -- Pfeile beidseitig gleich lang; die Zahl verlaengert nur eine Seite
              local ok = sym < 0.3 * tol or (k2 > k1 and k1 >= 1.5 * tol) or (k1 > k2 and k2 >= 1.5 * tol)
              if ok and (qa - pa) < 0.6 * (hi - lo) then
                local sc = dc + 0.01 * (qa - pa) + (known_k and math.min(math.abs(k1 - known_k), math.abs(k2 - known_k)) or 0)
                if sc < bscore then
                  bscore = sc
                  local c = (clo + chi) / 2
                  if hz then best = { pa, c, qa, c, p1 = { pa, pc }, p2 = { qa, pc } }
                  else best = { c, pa, c, qa, p1 = { pc, pa }, p2 = { pc, qa } } end
                end
              end
            end
          end
        end
      end
      if best then return best end
    end
    return nil
  end
  -- Masslinie fast am aeusseren Rand des Rahmens (weiter weg vom Bauteil)
  if horiz then
    local oy = (ho0 + ho1) / 2
    local y = (math.abs(y1 - oy) > math.abs(y0 - oy)) and (y1 - 0.08 * h) or (y0 + 0.08 * h)
    -- Masszahl aus den Hilfslinien selbst (Rahmenkanten = exakte Messpunkte von Vectric),
    -- der Fangpunkt bestimmt nur, wohin die Hilfslinie fuehrt
    return { x0, y, x1, y, p1 = { x0, ho0 }, p2 = { x1, ho1 } }
  else
    local ox = (vo0 + vo1) / 2
    local x = (math.abs(x1 - ox) > math.abs(x0 - ox)) and (x1 - 0.08 * w) or (x0 + 0.08 * w)
    return { x, y0, x, y1, p1 = { vo0, y0 }, p2 = { vo1, y1 } }
  end
end

-- Plausibilitaet eines erkannten waagrechten/senkrechten Vectric-Masses. Bei sehr kleinen Massen besteht
-- der Rahmen fast nur aus der Zahl; dann koennen falsche Punkte passen. Lieber weglassen als falsch zeichnen.
-- Rueckgabe: true = plausibel, sonst false und Grund (fuer die Diagnose)
local function DimPlausible(obj, l, in_mm)
  if not l or l.radius or l.angle or l.diag or not (l.p1 and l.p2) then return true end
  local okb, box = pcall(function() return obj:GetBoundingBox() end)
  if not okb or box == nil then return true end
  local hz = math.abs(l[2] - l[4]) < 1e-6
  local vt = math.abs(l[1] - l[3]) < 1e-6
  if not (hz or vt) then return true end            -- schraege Masse: eigene Regeln
  local tol = in_mm and 1.0 or 0.04
  local len = math.abs(hz and (l[3] - l[1]) or (l[4] - l[2]))
  local clo, chi = hz and box.MinY or box.MinX, hz and box.MaxY or box.MaxX
  local cross = chi - clo
  -- 1) Messpunkte weit weg vom Rahmen (quer zur Messrichtung)
  local limit = math.max(6 * tol, 1.5 * len, 1.2 * cross)
  for _, p in ipairs({ l.p1, l.p2 }) do
    local c = hz and p[2] or p[1]
    local d = (c < clo and clo - c) or (c > chi and c - chi) or 0
    if d > limit then return false, string.format("Messpunkt %.1f weit vom Rahmen", d) end
  end
  -- 1b) die beiden Messpunkte liegen quer weit auseinander (bei einem kleinen Mass: Punkte zweier
  --     verschiedener Kanten erwischt, z. B. 2,08 statt 1,03 an einem Schlitz)
  do
    local c1, c2 = hz and l.p1[2] or l.p1[1], hz and l.p2[2] or l.p2[1]
    if math.abs(c1 - c2) > math.max(3 * tol, 2 * len) then
      return false, string.format("Messpunkte quer %.1f auseinander", math.abs(c1 - c2))
    end
  end
  -- 1c) beide Messpunkte muessen quer auf derselben Seite des Rahmens liegen (Hilfslinien laufen vom
  --     Teil zur Masslinie); einer darueber und einer darunter bzw. im Rahmen -> falsche Punkte
  do
    local e = 0.3 * tol
    local function side(cc) if cc <= clo + e then return -1 elseif cc >= chi - e then return 1 end return 0 end
    local s1 = side(hz and l.p1[2] or l.p1[1])
    local s2 = side(hz and l.p2[2] or l.p2[1])
    if s1 ~= s2 or s1 == 0 then return false, "Messpunkte nicht auf derselben Seite" end
  end
  -- 2) beide Messpunkte mitten im Rahmen (quer): die Hilfslinien liefen durch die Zahl
  local m = 0.15 * cross
  local c1, c2 = hz and l.p1[2] or l.p1[1], hz and l.p2[2] or l.p2[1]
  if cross > 2 * tol and c1 > clo + m and c1 < chi - m and c2 > clo + m and c2 < chi - m then
    return false, "Messpunkte mitten im Rahmen"
  end
  return true
end

local function DiagDim(vd, l, pass)
  local okb, box = pcall(function() return vd.obj:GetBoundingBox() end)
  local okc, cn = pcall(function() return vd.obj.ClassName end)
  local b = (okb and box) and string.format("%.3f %.3f %.3f %.3f", box.MinX, box.MinY, box.MaxX, box.MaxY) or "?"
  local r
  if l == nil then r = "NICHT ERKANNT"
  elseif l.radius then r = string.format("RADIUS r=%.3f", l.r or 0)
  elseif l.angle then r = "WINKEL"
  else
    r = string.format("LINIE %.3f %.3f -> %.3f %.3f  Laenge %.3f", l[1], l[2], l[3], l[4],
                      math.sqrt((l[3] - l[1]) ^ 2 + (l[4] - l[2]) ^ 2))
    if l.p1 and l.p2 then r = r .. string.format("  Messpunkte %.3f %.3f / %.3f %.3f", l.p1[1], l.p1[2], l.p2[1], l.p2[2]) end
  end
  diag_lines[#diag_lines + 1] = tostring(okc and cn or "?") .. " | box " .. b .. " | " .. pass .. " | " .. r
  -- nicht erkannt: Eckpunkte der Vektoren in der Naehe mitschreiben (zum Nachvollziehen)
  if l == nil and okb and box and snap_verts then
    local mx = math.max(box.MaxX - box.MinX, box.MaxY - box.MinY)
    local pts, seen = {}, {}
    for _, v in ipairs(snap_verts) do
      if v[1] > box.MinX - mx and v[1] < box.MaxX + mx and v[2] > box.MinY - mx and v[2] < box.MaxY + mx then
        local k = string.format("%.3f %.3f", v[1], v[2])
        if not seen[k] and #pts < 40 then seen[k] = true; pts[#pts + 1] = k end
      end
    end
    diag_lines[#diag_lines + 1] = "    Punkte in der Naehe: " .. table.concat(pts, " | ")
  end
end

-- layer_filter: nil = alle sichtbaren Layer, sonst Tabelle { [NormName] = true } der gewaehlten Layer
-- Ersatz fuer ein nicht lesbares Vectric-Mass: Breite bzw. Hoehe des naechsten kleinen geschlossenen
-- Vektors, der beim Rahmen liegt (meist bemasst man so kleine Dinge wie Schlitze oder Bohrungen).
-- Liegt der Rahmen ueber/unter dem Teil -> Breite, links/rechts daneben -> Hoehe.
-- used: schon ersetzte Teile je Richtung, damit zwei Masse am selben Schlitz verschiedene Teile nehmen.
local function SubstDim(obj, boxes, used, in_mm, sheet)
  local okb, b = pcall(function() return obj:GetBoundingBox() end)
  if not okb or b == nil then return nil end
  local bw, bh = b.MaxX - b.MinX, b.MaxY - b.MinY
  local reach = math.max(in_mm and 6 or 0.25, 2 * math.max(bw, bh))
  local best, bscore = nil, math.huge
  for i, c in ipairs(boxes) do
    local gx = math.max(0, c.minx - b.MaxX, b.MinX - c.maxx)
    local gy = math.max(0, c.miny - b.MaxY, b.MinY - c.maxy)
    local gap = math.max(gx, gy)
    if gx == 0 and gy == 0 then              -- Rahmen liegt im Teil: Abstand zur naechsten Kante des Teils
      gap = math.min(b.MinX - c.minx, c.maxx - b.MaxX, b.MinY - c.miny, c.maxy - b.MaxY)
      if gap < 0 then gap = 0 end
    end
    if gap <= reach and c.sheet == sheet then
      -- klar ueber/unter dem Teil -> Breite, klar daneben -> Hoehe; liegt der Rahmen am Teil an oder
      -- darin, entscheidet seine Form (kleine Masse: Pfeile/Zahl liegen in Messrichtung)
      local hz
      if math.max(gx, gy) < (in_mm and 1.0 or 0.04) then hz = bw >= bh
      else hz = gy > gx end
      -- nur kleine Teile: Breite bzw. Hoehe hoechstens 4 x Rahmengroesse (kein ganzes Bauteil)
      local ext = hz and (c.maxx - c.minx) or (c.maxy - c.miny)
      if not used[i .. (hz and "h" or "v")] and ext <= 4 * math.max(bw, bh) then
        local size = math.max(c.maxx - c.minx, c.maxy - c.miny)
        local sc = gap + 0.05 * size
        if sc < bscore then best, bscore = { c = c, i = i, hz = hz }, sc end
      end
    end
  end
  if not best then return nil end
  local c = best.c
  used[best.i .. (best.hz and "h" or "v")] = true
  -- Masslinie auf Hoehe des Rahmens; liegt sie neben dem Teil, Hilfslinien bis zur naechsten Kante,
  -- liegt sie quer im Bereich des Teils, ohne Hilfslinien (Mass direkt am Teil)
  if best.hz then
    local y = (b.MinY + b.MaxY) / 2
    local ey = (y > c.maxy and c.maxy) or (y < c.miny and c.miny) or y
    return { c.minx, y, c.maxx, y, p1 = { c.minx, ey }, p2 = { c.maxx, ey }, star = true }
  end
  local x = (b.MinX + b.MaxX) / 2
  local ex = (x > c.maxx and c.maxx) or (x < c.minx and c.minx) or x
  return { x, c.miny, x, c.maxy, p1 = { ex, c.miny }, p2 = { ex, c.maxy }, star = true }
end

-- ------------------------------------------------------------------
-- Vectric-Bemassung direkt aus VCarve lesen (ab VCarve 13: CastCadObjectToCadDimension).
-- Liefert dieselbe Masslinien-Tabelle wie VectricDimLine, aber exakt (Messpunkte, Lage, Wert,
-- eigener Text). nil = nicht lesbar (dann bleibt die Erkennung aus der Zeichnung wie in 12.5).
-- ------------------------------------------------------------------
local DIM_API = type(CastCadObjectToCadDimension) == "function"
local vdim_api = 0                  -- davon direkt aus VCarve gelesen
local vdim_leader = 0               -- Hinweislinien (werden nicht gezeichnet)

local function DimFromApi(obj)
  if not DIM_API then return nil end
  local ok, d = pcall(CastCadObjectToCadDimension, obj)
  if not ok or not d then return nil end
  local okt, typ = pcall(function() return d.Type end)
  if not okt or typ == nil then return nil end
  local function P(i)
    local okp, q = pcall(function() return d:GetPoint(i) end)
    if okp and q then return { q.x, q.y } end
    return nil
  end
  local val = 0
  pcall(function() val = d.Value or 0 end)
  local text, num = nil, nil
  pcall(function()
    if d.UsesCustomText then text = d.Text
    else num = tostring(d.Text or ""):match("%-?%d+[%.,]?%d*") end   -- Zahl genau wie in VCarve (alle Stellen)
  end)
  local S, V, E, A, L, O = P(0), P(1), P(2), P(3), P(4), P(5)
  local function dist(p, q) return math.sqrt((q[1] - p[1]) ^ 2 + (q[2] - p[2]) ^ 2) end

  if typ == 0 or typ == 1 or typ == 2 then           -- Laenge (schraeg), horizontal, vertikal
    if not (S and E and L) then return nil end
    local l
    if typ == 1 then
      l = { S[1], L[2], E[1], L[2] }
    elseif typ == 2 then
      l = { L[1], S[2], L[1], E[2] }
    else
      local len = dist(S, E)
      if len < 1e-9 then return nil end
      local nx, ny = -(E[2] - S[2]) / len, (E[1] - S[1]) / len
      local o = (L[1] - S[1]) * nx + (L[2] - S[2]) * ny  -- Abstand der Masslinie (Zahl liegt auf ihr)
      l = { S[1] + o * nx, S[2] + o * ny, E[1] + o * nx, E[2] + o * ny }
    end
    if math.abs(l[1] - l[3]) < 1e-9 and math.abs(l[2] - l[4]) < 1e-9 then return nil end
    l.p1, l.p2, l.text, l.num, l.api = { S[1], S[2] }, { E[1], E[2] }, text, num, true
    return l
  end

  if typ == 3 or typ == 4 then                       -- Durchmesser, Radius
    local diam = (typ == 3)
    local cx, cy, r, px, py
    if diam and S and E then
      cx, cy, r, px, py = (S[1] + E[1]) / 2, (S[2] + E[2]) / 2, dist(S, E) / 2, E[1], E[2]
    else
      r = diam and val / 2 or val
      local on = O or A
      if not (on and L and r and r > 0) then return nil end
      local dl = dist(on, L)
      local ux, uy = 1, 0
      if dl > 1e-9 then ux, uy = (L[1] - on[1]) / dl, (L[2] - on[2]) / dl end
      -- Mittelpunkt liegt auf der Linie Bogenpunkt - Zahl: innen (Linie vom Mittelpunkt, steckt im Rahmen
      -- des Masses) oder gegenueber (Zahl aussen)
      local c1 = { on[1] + r * ux, on[2] + r * uy }
      local c2 = { on[1] - r * ux, on[2] - r * uy }
      local c = c2
      local okb, box = pcall(function() return obj:GetBoundingBox() end)
      if okb and box then
        local t = 0.01 * r + 0.5
        if c1[1] > box.MinX - t and c1[1] < box.MaxX + t and c1[2] > box.MinY - t and c1[2] < box.MaxY + t then c = c1 end
      end
      cx, cy, px, py = c[1], c[2], on[1], on[2]
    end
    local inside = false
    local okb, box = pcall(function() return obj:GetBoundingBox() end)
    if okb and box then
      local t = 0.01 * r + 0.5
      inside = cx > box.MinX - t and cx < box.MaxX + t and cy > box.MinY - t and cy < box.MaxY + t
    end
    return { cx, cy, px, py, radius = true, inside = inside, diam = diam,
             cx = cx, cy = cy, r = r, px = px, py = py, text = text, num = num, api = true }
  end

  if typ == 5 then                                   -- Winkel
    if not (S and V and E) then return nil end
    local tp = 2 * math.pi
    local as, ae = atan2(S[2] - V[2], S[1] - V[1]), atan2(E[2] - V[2], E[1] - V[1])
    local vr = A and dist(V, A) or 0.4 * math.min(dist(V, S), dist(V, E))
    local lab = L and atan2(L[2] - V[2], L[1] - V[1]) or nil
    local want = math.abs(val) * math.pi / 180
    local function inside(a0, sw, a)
      if not a then return true end
      if sw >= 0 then return ((a - a0) % tp) <= sw + 1e-6 end
      return ((a0 - a) % tp) <= -sw + 1e-6
    end
    local sw1 = ae - as
    while sw1 > math.pi do sw1 = sw1 - tp end
    while sw1 <= -math.pi do sw1 = sw1 + tp end
    local sw2 = (sw1 >= 0) and (sw1 - tp) or (sw1 + tp)
    local cands = { { as, sw1, false }, { as, sw2, false }, { as + math.pi, sw1, true }, { as + math.pi, sw2, true } }
    local pick = nil
    for _, c in ipairs(cands) do                     -- Bogen durch die Zahl, Winkel passt zum Wert
      if inside(c[1], c[2], lab) and (want <= 0 or math.abs(math.abs(c[2]) - want) < 0.01) then pick = c; break end
    end
    if not pick then
      for _, c in ipairs(cands) do if inside(c[1], c[2], lab) then pick = c; break end end
    end
    pick = pick or cands[1]
    local a0, sw = pick[1], pick[2]
    if sw < 0 then a0, sw = a0 + sw, -sw end         -- immer gegen den Uhrzeigersinn
    local la = pick[3] and vr * 1.15 or math.max(dist(V, S), dist(V, E))
    return { V[1] + la * math.cos(a0), V[2] + la * math.sin(a0),
             V[1] + la * math.cos(a0 + sw), V[2] + la * math.sin(a0 + sw),
             angle = true, vx = V[1], vy = V[2], vsa = a0, vsw = sw, vr = vr, text = text, num = num, api = true }
  end

  if typ == 6 then vdim_leader = vdim_leader + 1; return false end   -- Hinweislinie: bewusst weglassen
  return nil
end

local function CollectContours(job, selected_only, dim_layer, layer_filter)
  layer_colors = {}
  vdims = {}
  vdim_ok, vdim_unsure, vdim_subst, vdim_api, vdim_leader = 0, 0, 0, 0, 0
  local contours, dim_list = {}, {}
  local info = { names = {}, found = false, hidden = false }
  local dim_name = NormName(dim_layer)
  local lm = job.LayerManager
  local lpos = lm:GetHeadPosition()
  while lpos ~= nil do
    local layer
    layer, lpos = lm:GetNext(lpos)
    local lname = LayerName(layer)
    info.names[#info.names + 1] = (lname ~= "" and lname or "?") .. (layer.Visible and "" or " (-)")
    local is_dim = dim_name ~= "" and NormName(lname) == dim_name
    if is_dim then
      info.found = true
      if not layer.Visible then info.hidden = true end
    end
    local use
    if is_dim then use = custom_dims and layer.Visible   -- Individuelle Bemassung: Layer wie in VCarve angezeigt
    elseif selected_only then use = false
    elseif layer_filter then use = layer_filter[NormName(lname)] == true   -- auch ausgeblendete
    else use = layer.Visible end
    local lcol = (not is_dim) and LayerColour(layer) or nil
    if not is_dim then
      if lcol then layer_color_ok = layer_color_ok + 1 else layer_color_fail = layer_color_fail + 1 end
      -- eigene Tabelle je Layer: Farbe + Layername (fuer Linienart / Staerke je Layer)
      lcol = { lcol and lcol[1] or 0, lcol and lcol[2] or 0, lcol and lcol[3] or 0,
               lname = NormName((lname:gsub("|", "/"))) }
      local iok, lid = pcall(function() return tostring(layer.Id) end)
      if iok and lid ~= nil then layer_colors[lid] = lcol end
    end
    if use then
      local pos = layer:GetHeadPosition()
      while pos ~= nil do
        local obj
        obj, pos = layer:GetNext(pos)
        AddObject(obj, is_dim and dim_list or contours, nil, nil, lcol)
      end
    elseif use_vdims and not selected_only then
      -- Layer wird nicht gedruckt (ausgeblendet / nicht gewaehlt): nur seine Vectric-Bemassungen
      local pos = layer:GetHeadPosition()
      while pos ~= nil do
        local obj
        obj, pos = layer:GetNext(pos)
        local okc, cn = pcall(function() return obj.ClassName end)
        if okc and type(cn) == "string" and cn:find("Dimension") then
          vdims[#vdims + 1] = { obj = obj, sheet = ObjSheet(obj) }
        end
      end
    end
  end
  local dim_lines = ContoursToDimLines(dim_list)
  info.objects = #dim_list
  if selected_only then
    local sel = job.Selection
    local pos = sel:GetHeadPosition()
    while pos ~= nil do
      local obj
      obj, pos = sel:GetNext(pos)
      local lok, lid = pcall(function() return tostring(obj.LayerId) end)
      AddObject(obj, contours, nil, nil, lok and layer_colors[lid] or nil)
    end
    -- mit ausgewaehlte Hilfslinien nicht als Zeichnung ausgeben
    local keep = {}
    for _, c in ipairs(contours) do
      local x1, y1, x2, y2 = ContourEnds(c.contour)
      local dup = false
      if x1 and not c.contour.IsClosed then
        for _, l in ipairs(dim_lines) do
          if math.abs(x1 - l[1]) + math.abs(y1 - l[2]) + math.abs(x2 - l[3]) + math.abs(y2 - l[4]) < 1e-6 then
            dup = true
          end
        end
      end
      if not dup then keep[#keep + 1] = c end
    end
    contours = keep
  end
  -- Vectric-Bemassungen der gedruckten Layer bzw. der Auswahl als Masslinien
  -- 1. Durchgang: eindeutige Masse; dabei den Pfeil-Ueberstand k schmaler Masse lernen
  if vdims_off then vdims = {} end   -- Vectric-Bemassungen bewusst weglassen
  -- Ab VCarve 13: Masse direkt aus VCarve lesen; nur was so nicht geht, laeuft durch die Erkennung (12.5-Weg)
  if DIM_API then
    local rest = {}
    for _, vd in ipairs(vdims) do
      local okd, l = pcall(DimFromApi, vd.obj)
      if okd and l then
        l.sheet = vd.sheet
        dim_lines[#dim_lines + 1] = l
        vdim_ok, vdim_api = vdim_ok + 1, vdim_api + 1
      elseif not (okd and l == false) then
        rest[#rest + 1] = vd
      end
    end
    vdims = rest
  end
  local open, known_k = {}, nil
  for _, vd in ipairs(vdims) do
    local l, k = VectricDimLine(job, vd.obj, job.InMM, nil)
    if l then
      local okp, why = DimPlausible(vd.obj, l, job.InMM)
      if not okp then DiagDim(vd, l, "1 VERWORFEN (" .. why .. ")"); l, k = nil, nil end
    end
    if k and not known_k then known_k = k end
    if l then DiagDim(vd, l, "1") end
    if l then
      l.sheet = vd.sheet
      dim_lines[#dim_lines + 1] = l
      vdim_ok = vdim_ok + 1
    else
      open[#open + 1] = vd
    end
  end
  -- 2. Durchgang: schmale Masse mit der Zahl in Messrichtung (brauchen k)
  local bad = {}
  for _, vd in ipairs(open) do
    local l = known_k and VectricDimLine(job, vd.obj, job.InMM, known_k) or nil
    if l then
      local okp, why = DimPlausible(vd.obj, l, job.InMM)
      if not okp then DiagDim(vd, l, "2 VERWORFEN (" .. why .. ")"); l = nil end
    end
    DiagDim(vd, l, "2")
    if l then
      l.sheet = vd.sheet
      dim_lines[#dim_lines + 1] = l
      vdim_ok = vdim_ok + 1
    else
      vdim_unsure = vdim_unsure + 1
      bad[#bad + 1] = vd
    end
  end
  -- Nicht lesbare Vectric-Masse durch ein Mass aus der Geometrie ersetzen (mit * markiert), wenn eingeschaltet
  if #bad > 0 and subst_on then
    local boxes = {}
    for _, c in ipairs(contours) do
      if c.contour.IsClosed then
        local okp, p = pcall(ContourToPath, c.contour, job.InMM and 0.2 or 0.008)
        if okp and p and p.maxx > p.minx and p.maxy > p.miny then
          -- Gruppen (meist Schrift in Kurven) nicht als Ersatz verwenden
          if not c.in_group then
            boxes[#boxes + 1] = { minx = p.minx, miny = p.miny, maxx = p.maxx, maxy = p.maxy, sheet = c.sheet }
          end
        end
      end
    end
    -- Teile, deren Breite/Hoehe schon ein Vectric-Mass zeigt, nicht noch einmal ersetzen
    local used, e = {}, job.InMM and 0.05 or 0.002
    for i, bx in ipairs(boxes) do
      for _, l in ipairs(dim_lines) do
        if l.p1 and not l.radius and not l.angle then
          local a1, a2 = math.min(l[1], l[3]), math.max(l[1], l[3])
          local b1, b2 = math.min(l[2], l[4]), math.max(l[2], l[4])
          if math.abs(l[2] - l[4]) < 1e-6 and math.abs(a1 - bx.minx) < e and math.abs(a2 - bx.maxx) < e then used[i .. "h"] = true end
          if math.abs(l[1] - l[3]) < 1e-6 and math.abs(b1 - bx.miny) < e and math.abs(b2 - bx.maxy) < e then used[i .. "v"] = true end
        end
      end
    end
    for _, vd in ipairs(bad) do
      local l = SubstDim(vd.obj, boxes, used, job.InMM, vd.sheet)
      if l then
        l.sheet = vd.sheet
        dim_lines[#dim_lines + 1] = l
        vdim_subst = vdim_subst + 1
        DiagDim(vd, l, "ERSATZ *")
      end
    end
  end
  return contours, dim_lines, info
end

-- ------------------------------------------------------------------
-- Zeichen-Befehle fuer Bemassung (alles in PDF-Punkten)
-- ------------------------------------------------------------------
local Draw = {}
Draw.__index = Draw

function Draw.new(font_size, line_w)
  return setmetatable({ s = {}, fs = font_size, lw = line_w, arrow = 2.5 * MM, boxes = {},
                        inline = true }, Draw)   -- inline: Masszahl in der Masslinie (wie Vectric)
end
-- Flaeche einer Beschriftung (x0, y0, x1, y1), damit sich Zahlen nicht ueberdecken
local function TextBox(x, y, str, size, rotated, align)
  local w = TextWidth(str, size)
  local shift = (align == "left") and 0 or (align == "right") and w or w / 2
  if rotated then return { x - 0.8 * size, y - shift, x + 0.2 * size, y - shift + w } end
  return { x - shift, y - 0.25 * size, x - shift + w, y + 0.8 * size }
end
function Draw:boxFree(b)
  local pad = 0.5 * MM
  for _, o in ipairs(self.boxes) do
    if b[1] < o[3] + pad and b[3] > o[1] - pad and b[2] < o[4] + pad and b[4] > o[2] - pad then
      return false
    end
  end
  return true
end
function Draw:add(x) self.s[#self.s + 1] = x end
function Draw:line(x1, y1, x2, y2)
  self:add(f(x1) .. " " .. f(y1) .. " m " .. f(x2) .. " " .. f(y2) .. " l S")
end
-- Linie von (x1,y1) nach (x2,y2) mit einer Luecke der halben Laenge 'half' um den Punkt
-- im Abstand t (PDF-Punkte) von (x1,y1) - dort sitzt die Masszahl
function Draw:lineGap(x1, y1, x2, y2, t, half)
  local dx, dy = x2 - x1, y2 - y1
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 1e-6 then return end
  local ux, uy = dx / len, dy / len
  local a, b = t - half, t + half
  if a > 0 then self:line(x1, y1, x1 + ux * a, y1 + uy * a) end
  if b < len then self:line(x1 + ux * b, y1 + uy * b, x2, y2) end
end
-- halbe Luecke fuer eine Masszahl (Zahl plus etwas Luft)
function Draw:gapHalf(label)
  return TextWidth(label, self.fs) / 2 + 0.8 * MM
end
function Draw:arrowhead(x, y, dx, dy)       -- Spitze bei x,y; zeigt Richtung dx,dy
  local a, w = self.arrow, self.arrow * 0.3
  local bx, by = x - dx * a, y - dy * a
  self:add(f(x) .. " " .. f(y) .. " m " ..
           f(bx - dy * w) .. " " .. f(by + dx * w) .. " l " ..
           f(bx + dy * w) .. " " .. f(by - dx * w) .. " l f")
end
function Draw:text(x, y, str, size, rotated, align)
  size = size or self.fs
  self.boxes[#self.boxes + 1] = TextBox(x, y, str, size, rotated, align)
  local w = TextWidth(str, size)
  local shift = (align == "left") and 0 or (align == "right") and w or w / 2
  if rotated then
    self:add("BT /F1 " .. f(size) .. " Tf 0 1 -1 0 " .. f(x) .. " " .. f(y - shift) ..
             " Tm " .. PdfStr(str) .. " Tj ET")
  else
    self:add("BT /F1 " .. f(size) .. " Tf 1 0 0 1 " .. f(x - shift) .. " " .. f(y) ..
             " Tm " .. PdfStr(str) .. " Tj ET")
  end
end
-- waagrechtes Mass: von xa bis xb, Bezugskante yref, Masslinie bei yline (darunter)
-- Mass zu kurz fuer Pfeile und Zahl innen? (dann wie bei Vectric: Pfeile von aussen,
-- Zahl daneben mit verlaengerter Masslinie)
function Draw:narrow(len, label)
  return len < 2 * self.arrow + TextWidth(label, self.fs) + 2 * MM
end
-- brk: Hilfslinie unterbrechen (kurzes Stueck am Teil, dann erst ab dieser Kante bis zur Masslinie)
function Draw:hdim(xa, xb, yref, yline, label, inner, brk)
  local gap, over = EXT_GAP, 1.5 * MM
  if not inner then                                -- Innenmass: keine Masshilfslinien
    local sg = (yline > yref) and 1 or -1          -- Masslinie ueber (1) oder unter (-1) dem Teil
    if brk and sg < 0 and brk < yref - gap - 5 * MM then
      for _, x in ipairs({ xa, xb }) do
        self:line(x, yref - gap, x, yref - gap - 3 * MM)
        self:line(x, brk - gap, x, yline - over)
      end
    else
      self:line(xa, yref + sg * gap, xa, yline + sg * over)
      self:line(xb, yref + sg * gap, xb, yline + sg * over)
    end
  end
  if self:narrow(xb - xa, label) then
    local e = self.arrow + 2 * MM
    local tx = xa - e - 1 * MM                       -- Zahl links daneben
    self:line(tx, yline, xb + e, yline)
    self:arrowhead(xa, yline, 1, 0)
    self:arrowhead(xb, yline, -1, 0)
    self:text(tx - 0.5 * MM, yline - self.fs * 0.35, label, nil, false, "right")
    return
  end
  self:arrowhead(xa, yline, -1, 0)
  self:arrowhead(xb, yline, 1, 0)
  local len, half = xb - xa, self:gapHalf(label)
  -- Lage der Zahl entlang der Linie: mittig; bei Innenmassen notfalls seitlich ausweichen
  local t = len / 2
  if inner then
    -- bei zwei Innenmassen im selben Teil: waagrechte Zahl rechts, senkrechte unten
    local cand = (inner == "pair") and { 0.68, 0.72, 0.64, 0.76, 0.6, 0.8, 0.56, 0.5, 0.84, 0.4 }
                                   or { 0.5, 0.4, 0.6, 0.35, 0.65, 0.3, 0.7, 0.25, 0.75, 0.2, 0.8 }
    for _, f in ipairs(cand) do
      local d = f * len
      if d - half >= self.arrow and len - d - half >= self.arrow then
        local yy = self.inline and (yline - self.fs * 0.35) or (yline + 1 * MM)
        if self:boxFree(TextBox(xa + d, yy, label, self.fs)) then t = d; break end
      end
    end
  end
  if self.inline then                               -- Zahl in der Masslinie
    self:lineGap(xa, yline, xb, yline, t, half)
    self:text(xa + t, yline - self.fs * 0.35, label)
    return
  end
  self:line(xa, yline, xb, yline)
  self:text(xa + t, yline + 1 * MM, label)
end
-- Text entlang einer Richtung (Winkel in Bogenmass), mittig bei x,y
-- Flaeche eines gedrehten Textes (achsparalleler Rahmen um die gedrehte Schrift)
function Draw:angleBox(x, y, str, ang)
  local size = self.fs
  local w = TextWidth(str, size)
  local c, s = math.cos(ang), math.sin(ang)
  local x0, y0 = x - c * w / 2, y - s * w / 2
  local xs, ys = {}, {}
  for _, p in ipairs({ { 0, -0.25 * size }, { w, -0.25 * size }, { 0, 0.8 * size }, { w, 0.8 * size } }) do
    xs[#xs + 1] = x0 + c * p[1] - s * p[2]
    ys[#ys + 1] = y0 + s * p[1] + c * p[2]
  end
  local b = { xs[1], ys[1], xs[1], ys[1] }
  for i = 2, 4 do
    b[1] = math.min(b[1], xs[i]); b[2] = math.min(b[2], ys[i])
    b[3] = math.max(b[3], xs[i]); b[4] = math.max(b[4], ys[i])
  end
  return b
end
function Draw:textAngle(x, y, str, ang)
  local size = self.fs
  local w = TextWidth(str, size)
  local c, s = math.cos(ang), math.sin(ang)
  local x0, y0 = x - c * w / 2, y - s * w / 2
  self.boxes[#self.boxes + 1] = self:angleBox(x, y, str, ang)
  self:add("BT /F1 " .. f(size) .. " Tf " .. f(c) .. " " .. f(s) .. " " .. f(-s) .. " " .. f(c) ..
           " " .. f(x0) .. " " .. f(y0) .. " Tm " .. PdfStr(str) .. " Tj ET")
end
-- Manuelles Mass von Punkt 1 nach Punkt 2 (Masslinie liegt auf der Hilfslinie)
function Draw:alignedDim(x1, y1, x2, y2, label)
  local dx, dy = x2 - x1, y2 - y1
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 1e-6 then return end
  local ux, uy = dx / len, dy / len
  local nx, ny = -uy, ux                        -- Normale (links der Linie)
  local tick = 1.5 * MM
  self:line(x1 - nx * tick, y1 - ny * tick, x1 + nx * tick, y1 + ny * tick)
  self:line(x2 - nx * tick, y2 - ny * tick, x2 + nx * tick, y2 + ny * tick)
  local ang = atan2(uy, ux)
  if ang > math.pi / 2 + 1e-6 or ang <= -math.pi / 2 + 1e-6 then   -- Text lesbar halten
    ang = ang + math.pi
  end
  local tnx, tny = -math.sin(ang), math.cos(ang)   -- "oberhalb" des Textes
  -- belegte Linie merken (nur fast waagrecht/senkrecht), damit Nachbarzahlen nicht darauf landen
  local function keepLine(ax, ay, bx, by)
    if math.abs(ax - bx) < 0.05 * len + 1e-6 or math.abs(ay - by) < 0.05 * len + 1e-6 then
      local p = 0.4 * MM
      self.boxes[#self.boxes + 1] = { math.min(ax, bx) - p, math.min(ay, by) - p, math.max(ax, bx) + p, math.max(ay, by) + p }
    end
  end
  -- Zahl ueber bzw. unter der Linie (nicht dazwischen); zuerst mittig, sonst entlang verschoben
  local function textBeside(cands)
    local fx, fy
    for _, c in ipairs(cands) do
      if fx == nil then fx, fy = c[1], c[2] end
      if self:boxFree(self:angleBox(c[1], c[2], label, ang)) then fx, fy = c[1], c[2]; break end
    end
    self:textAngle(fx, fy, label, ang)
  end
  local function aboveBelow(t, level)
    local mx, my = x1 + dx * t, y1 + dy * t
    local up = 0.7 * MM + (level or 0) * self.fs * 1.15
    local dn = 1 * MM + self.fs * 0.75 + (level or 0) * self.fs * 1.15
    return { { mx + tnx * up, my + tny * up }, { mx - tnx * dn, my - tny * dn } }
  end
  -- Ausweichplaetze: mittig, seitlich verschoben, dann eine bzw. zwei Reihen weiter aussen
  local function stack(ts)
    local cands = {}
    for level = 0, 2 do
      for side = 1, 2 do                       -- erst alle Plaetze oberhalb, dann unterhalb
        for _, t in ipairs(ts) do cands[#cands + 1] = aboveBelow(t, level)[side] end
      end
    end
    return cands
  end

  if self:narrow(len, label) then
    if len >= 2 * self.arrow + 1 * MM then
      -- Pfeile passen noch hinein, nur die Zahl nicht: Pfeile innen, Zahl ueber/unter die Linie
      self:line(x1, y1, x2, y2)
      self:arrowhead(x1, y1, -ux, -uy)
      self:arrowhead(x2, y2, ux, uy)
      textBeside(stack({ 0.5, 0.3, 0.7 }))
      keepLine(x1, y1, x2, y2)
      return
    end
    -- auch die Pfeile passen nicht: Pfeile von aussen, Zahl daneben (wie Vectric) -
    -- ist dort belegt (z. B. Masskette), ueber/unter das Mass
    local e = self.arrow + 2 * MM
    self:line(x1 - ux * e, y1 - uy * e, x2 + ux * e, y2 + uy * e)
    self:arrowhead(x1, y1, ux, uy)
    self:arrowhead(x2, y2, -ux, -uy)
    local tw = TextWidth(label, self.fs)
    -- auf der Seite, die beim Lesen links bzw. unten liegt
    local sx, sy, sgn = x1, y1, -1
    if ux < -1e-6 or (math.abs(ux) <= 1e-6 and uy < 0) then sx, sy, sgn = x2, y2, 1 end
    local ex, ey = sx + sgn * ux * (e + 1 * MM), sy + sgn * uy * (e + 1 * MM)
    local cx, cy = ex + sgn * ux * (tw / 2 + 0.5 * MM), ey + sgn * uy * (tw / 2 + 0.5 * MM)
    local bx, by = cx - tnx * self.fs * 0.35, cy - tny * self.fs * 0.35
    if self:boxFree(self:angleBox(bx, by, label, ang)) then
      self:line(sx + sgn * ux * e, sy + sgn * uy * e, ex, ey)
      self:textAngle(bx, by, label, ang)
    else
      local cands = stack({ 0.5 })
      -- notfalls auf der anderen Seite daneben
      local ox, oy = (sx == x1) and x2 or x1, (sx == x1) and y2 or y1
      local og = -sgn
      local qx, qy = ox + og * ux * (e + 1 * MM + tw / 2 + 0.5 * MM), oy + og * uy * (e + 1 * MM + tw / 2 + 0.5 * MM)
      cands[#cands + 1] = { qx - tnx * self.fs * 0.35, qy - tny * self.fs * 0.35 }
      cands[#cands + 1] = { bx, by }
      textBeside(cands)
    end
    keepLine(x1 - ux * e, y1 - uy * e, x2 + ux * e, y2 + uy * e)
    return
  end

  self:arrowhead(x1, y1, -ux, -uy)
  self:arrowhead(x2, y2, ux, uy)
  if self.inline then
    -- Zahl in der Masslinie; liegt dort schon eine andere Zahl, entlang der Linie ausweichen
    -- (die Luecke muss auf beiden Seiten noch Platz fuer den Pfeil lassen)
    local half = self:gapHalf(label)
    local bt, bx, by
    for _, t in ipairs({ 0.5, 0.35, 0.65, 0.25, 0.75, 0.15, 0.85 }) do
      local d = t * len
      if d - half >= self.arrow and len - d - half >= self.arrow then
        local cx, cy = x1 + ux * d - tnx * self.fs * 0.35, y1 + uy * d - tny * self.fs * 0.35
        if bt == nil then bt, bx, by = d, cx, cy end
        if self:boxFree(self:angleBox(cx, cy, label, ang)) then bt, bx, by = d, cx, cy; break end
      end
    end
    if bt == nil then bt = len / 2; bx, by = x1 + ux * bt - tnx * self.fs * 0.35, y1 + uy * bt - tny * self.fs * 0.35 end
    self:lineGap(x1, y1, x2, y2, bt, half)
    self:textAngle(bx, by, label, ang)
    keepLine(x1, y1, x2, y2)
    return
  end
  self:line(x1, y1, x2, y2)
  -- Zahl moeglichst mittig; liegt dort schon eine andere Zahl, entlang der Linie ausweichen
  local mx, my
  for _, t in ipairs({ 0.5, 0.35, 0.65, 0.25, 0.75, 0.15, 0.85 }) do
    local cx, cy = x1 + dx * t + tnx * 1 * MM, y1 + dy * t + tny * 1 * MM
    if mx == nil then mx, my = cx, cy end
    if self:boxFree(self:angleBox(cx, cy, label, ang)) then mx, my = cx, cy; break end
  end
  self:textAngle(mx, my, label, ang)
  keepLine(x1, y1, x2, y2)
end
-- Mass parallel zu einer schraegen Linie, um 'off' nach unten/links versetzt, mit Hilfslinien
function Draw:offsetDim(x1, y1, x2, y2, label, off)
  local dx, dy = x2 - x1, y2 - y1
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 1e-6 then return end
  local nx, ny = -dy / len, dx / len
  if ny > 1e-9 or (math.abs(ny) <= 1e-9 and nx > 0) then nx, ny = -nx, -ny end   -- nach unten/links
  local gap, over = EXT_GAP, 1.5 * MM
  self:line(x1 + nx * gap, y1 + ny * gap, x1 + nx * (off + over), y1 + ny * (off + over))
  self:line(x2 + nx * gap, y2 + ny * gap, x2 + nx * (off + over), y2 + ny * (off + over))
  self:alignedDim(x1 + nx * off, y1 + ny * off, x2 + nx * off, y2 + ny * off, label)
end
-- Winkelmass: Scheitel vx,vy, Schenkel Richtung a und b (alles in PDF-Punkten)
function Draw:angleDim(vx, vy, ax, ay, bx, by, label, fixed)
  local la = math.sqrt((ax - vx) ^ 2 + (ay - vy) ^ 2)
  local lb = math.sqrt((bx - vx) ^ 2 + (by - vy) ^ 2)
  if la < 1e-6 or lb < 1e-6 then return end
  local a1 = atan2(ay - vy, ax - vx)
  local sweep = atan2(by - vy, bx - vx) - a1
  while sweep > math.pi do sweep = sweep - 2 * math.pi end
  while sweep <= -math.pi do sweep = sweep + 2 * math.pi end
  if sweep < 0 then a1, sweep = a1 + sweep, -sweep end        -- immer gegen den Uhrzeigersinn
  -- Bogenradius: knapp die Haelfte des kuerzeren Schenkels, 4 bis 10 mm
  -- (grosse Boegen ueberdecken sich bei kleinen Teilen sonst gegenseitig)
  local r = math.max(4 * MM, math.min(10 * MM, 0.45 * math.min(la, lb)))
  if fixed then a1, sweep, r = fixed.a1, fixed.sweep, fixed.r end   -- Lage wie in Vectric (auch > 180 Grad)
  -- Schenkel bis zum Bogen verlaengern, falls sie kuerzer sind
  local function leg(len, ang)
    if len < r then
      self:line(vx + math.cos(ang) * len, vy + math.sin(ang) * len,
                vx + math.cos(ang) * (r + 1 * MM), vy + math.sin(ang) * (r + 1 * MM))
    end
  end
  leg(la, atan2(ay - vy, ax - vx)); leg(lb, atan2(by - vy, bx - vx))
  -- Bogen als Polylinie
  local n = math.max(8, math.ceil(sweep * 24))
  local parts = { f(vx + r * math.cos(a1)) .. " " .. f(vy + r * math.sin(a1)) .. " m" }
  for i = 1, n do
    local a = a1 + sweep * i / n
    parts[#parts + 1] = f(vx + r * math.cos(a)) .. " " .. f(vy + r * math.sin(a)) .. " l"
  end
  self:add(table.concat(parts, " ") .. " S")
  -- Pfeile an beiden Bogenenden (tangential)
  local a2 = a1 + sweep
  local inside = r * sweep > 2.5 * self.arrow                   -- genug Platz fuer Pfeile innen?
  local s1 = inside and 1 or -1
  self:arrowhead(vx + r * math.cos(a1), vy + r * math.sin(a1), s1 * math.sin(a1), -s1 * math.cos(a1))
  self:arrowhead(vx + r * math.cos(a2), vy + r * math.sin(a2), -s1 * math.sin(a2), s1 * math.cos(a2))
  -- Text ausserhalb der Bogenmitte
  local am = a1 + sweep / 2
  local tr = r + 1.5 * MM + self.fs * 0.8
  local px, py = vx + tr * math.cos(am), vy + tr * math.sin(am) - self.fs * 0.35
  -- liegt dort schon eine andere Zahl, weiter nach aussen bzw. leicht seitlich ausweichen
  if not self:boxFree(TextBox(px, py, label, self.fs)) then
    local found = false
    for step = 1, 4 do
      for _, da in ipairs({ 0, 0.25, -0.25 }) do
        local a = am + da * sweep
        local t = tr + step * self.fs * 1.1
        local qx, qy = vx + t * math.cos(a), vy + t * math.sin(a) - self.fs * 0.35
        if self:boxFree(TextBox(qx, qy, label, self.fs)) then
          px, py, found = qx, qy, true
          break
        end
      end
      if found then break end
    end
  end
  self:text(px, py, label)
end
-- Radius: Pfeil von aussen auf den Bogen (Punkt px,py), Mittelpunkt cx,cy
-- Kreisdurchmesser: Masslinie innen durch den Mittelpunkt, Pfeile an den Kreis, Zahl darueber.
-- Ist der Kreis dafuer zu klein: Pfeile von aussen, Zahl rechts daneben (wie bei Vectric).
function Draw:diameter(cx, cy, r, label)
  local x1, x2 = cx - r, cx + r
  if not self:narrow(2 * r, label) then
    self:arrowhead(x1, cy, -1, 0)
    self:arrowhead(x2, cy, 1, 0)
    if self.inline then                             -- Zahl mittig in der Masslinie
      self:lineGap(x1, cy, x2, cy, r, self:gapHalf(label))
      self:text(cx, cy - self.fs * 0.35, label)
      return
    end
    self:line(x1, cy, x2, cy)
    -- Zahl ueber der Linie; ist dort belegt, darunter
    local ty = cy + 1 * MM
    if not self:boxFree(TextBox(cx, ty, label, self.fs)) then ty = cy - 1 * MM - self.fs * 0.8 end
    self:text(cx, ty, label)
  else
    local e = self.arrow + 2 * MM
    self:line(x1 - e, cy, x2 + e + 1 * MM, cy)
    self:arrowhead(x1, cy, 1, 0)
    self:arrowhead(x2, cy, -1, 0)
    self:text(x2 + e + 1.5 * MM, cy - self.fs * 0.35, label, nil, false, "left")
  end
end
-- Radius von innen (wie Vectric): Linie vom Mittelpunkt zum Bogen, Pfeil am Bogen,
-- Zahl entlang der Linie
function Draw:radiusInside(cx, cy, px, py, label)
  local dx, dy = px - cx, py - cy
  local len = math.sqrt(dx * dx + dy * dy)
  if len < 1e-6 then return end
  local ux, uy = dx / len, dy / len
  self:line(cx, cy, px, py)
  self:arrowhead(px, py, ux, uy)
  local ang = atan2(uy, ux)
  if ang > math.pi / 2 + 1e-6 or ang <= -math.pi / 2 + 1e-6 then ang = ang + math.pi end
  local tnx, tny = -math.sin(ang), math.cos(ang)
  local mx, my
  for _, t in ipairs({ 0.5, 0.35, 0.65, 0.25, 0.75 }) do
    local x, y = cx + dx * t + tnx * 1 * MM, cy + dy * t + tny * 1 * MM
    if mx == nil then mx, my = x, y end
    if self:boxFree(self:angleBox(x, y, label, ang)) then mx, my = x, y; break end
  end
  self:textAngle(mx, my, label, ang)
end

function Draw:radius(cx, cy, px, py, label, sa, sw)
  local function place(qx, qy, l)
    local dx, dy = qx - cx, qy - cy
    local len = math.sqrt(dx * dx + dy * dy)
    if len < 1e-6 then return nil end
    dx, dy = dx / len, dy / len
    local side = (dx >= 0) and 1 or -1
    local align = side > 0 and "left" or "right"
    local ox, oy = qx + dx * l, qy + dy * l
    local sx = ox + side * 2 * MM
    local tx, ty = sx + side * 0.8 * MM, oy - self.fs * 0.35
    return { qx = qx, qy = qy, dx = dx, dy = dy, ox = ox, oy = oy, sx = sx, tx = tx, ty = ty, align = align,
             free = self:boxFree(TextBox(tx, ty, label, self.fs, false, align)) }
  end
  local best = place(px, py, 6 * MM)
  if not best then return end
  if not best.free and sa and sw then
    -- 1) entlang des Bogens seitlich ausweichen (gleiche kurze Hinweislinie)
    local r = math.sqrt((px - cx) ^ 2 + (py - cy) ^ 2)
    for _, t in ipairs({ 0.4, 0.6, 0.3, 0.7, 0.2, 0.8, 0.12, 0.88 }) do
      local a = sa + sw * t
      local c = place(cx + r * math.cos(a), cy + r * math.sin(a), 6 * MM)
      if c and c.free then best = c; break end
    end
  end
  if not best.free then
    -- 2) sonst die Hinweislinie verlaengern (Beschriftungen staffeln sich nach aussen)
    for step = 1, 8 do
      local c = place(px, py, 6 * MM + step * self.fs * 1.3)
      if c and c.free then best = c; break end
    end
  end
  self:line(best.qx, best.qy, best.ox, best.oy)
  self:line(best.ox, best.oy, best.sx, best.oy)
  self:arrowhead(best.qx, best.qy, -best.dx, -best.dy)
  self:text(best.tx, best.ty, label, nil, false, best.align)
end
-- senkrechtes Mass: von ya bis yb, Bezugskante xref, Masslinie bei xline (links)
function Draw:vdim(ya, yb, xref, xline, label, inner, brk)
  local gap, over = EXT_GAP, 1.5 * MM
  if not inner then                                -- Innenmass: keine Masshilfslinien
    local sg = (xline > xref) and 1 or -1          -- Masslinie rechts (1) oder links (-1) vom Teil
    if brk and sg < 0 and brk < xref - gap - 5 * MM then
      for _, y in ipairs({ ya, yb }) do
        self:line(xref - gap, y, xref - gap - 3 * MM, y)
        self:line(brk - gap, y, xline - over, y)
      end
    else
      self:line(xref + sg * gap, ya, xline + sg * over, ya)
      self:line(xref + sg * gap, yb, xline + sg * over, yb)
    end
  end
  if self:narrow(yb - ya, label) then
    local e = self.arrow + 2 * MM
    local ty = ya - e - 1 * MM                       -- Zahl unten daneben
    self:line(xline, ty, xline, yb + e)
    self:arrowhead(xline, ya, 0, 1)
    self:arrowhead(xline, yb, 0, -1)
    self:text(xline + self.fs * 0.35, ty - 0.5 * MM, label, nil, true, "right")
    return
  end
  self:arrowhead(xline, ya, 0, -1)
  self:arrowhead(xline, yb, 0, 1)
  local len, half = yb - ya, self:gapHalf(label)
  local t = len / 2
  if inner then
    local cand = (inner == "pair") and { 0.32, 0.28, 0.36, 0.24, 0.4, 0.2, 0.44, 0.5, 0.16, 0.6 }
                                   or { 0.5, 0.4, 0.6, 0.35, 0.65, 0.3, 0.7, 0.25, 0.75, 0.2, 0.8 }
    for _, f in ipairs(cand) do
      local d = f * len
      if d - half >= self.arrow and len - d - half >= self.arrow then
        local xx = self.inline and (xline + self.fs * 0.35) or (xline - 1 * MM)
        if self:boxFree(TextBox(xx, ya + d, label, self.fs, true)) then t = d; break end
      end
    end
  end
  if self.inline then                               -- Zahl in der Masslinie (gedreht)
    self:lineGap(xline, ya, xline, yb, t, half)
    self:text(xline + self.fs * 0.35, ya + t, label, nil, true)
    return
  end
  self:line(xline, ya, xline, yb)
  self:text(xline - 1 * MM, ya + t, label, nil, true)
end

-- ------------------------------------------------------------------
-- PDF schreiben
-- ------------------------------------------------------------------
-- ------------------------------------------------------------------
-- Seiten (Sheets) des Jobs
-- ------------------------------------------------------------------
-- Liste der Sheets { {id=..., name=...}, ... } und die aktive Sheet-Id
local function JobSheets(job)
  local list, active = {}, nil
  pcall(function()
    local sm = job.SheetManager
    sheet_mgr = sm
    active = sm.ActiveSheetId
    for id in sm:GetSheetIds() do
      local ok, name = pcall(function() return sm:GetSheetName(id) end)
      local key = SheetKey(id)
      if key == "?" then key = "#" .. (#list + 1) end
      list[#list + 1] = { id = id, key = key, name = (ok and SafeStr(name)) or key }
    end
  end)
  return list, active
end

-- Schluessel -> Eintrag in der Seiten-Liste (Name fuer die Seite)
local function SheetForKey(list, key)
  for _, sh in ipairs(list) do if sh.key == key then return sh end end
  local n = tonumber(key)                       -- Objekte zaehlen evtl. 0, 1, 2 ...
  if n and list[n + 1] then return list[n + 1] end
  return nil
end

-- Welcher Schluessel gehoert zur aktiven Seite?
local function ActiveSheetKey(list, active_key, keys)
  if active_key == nil then return nil end
  for _, k in ipairs(keys) do if k == active_key then return k end end
  for pos, sh in ipairs(list) do
    if sh.key == active_key then
      for _, k in ipairs(keys) do if k == tostring(pos - 1) then return k end end
      for _, k in ipairs(keys) do if k == tostring(pos) then return k end end
    end
  end
  return nil
end

-- pages = { { w = Breite, h = Hoehe, stream = Inhalt }, ... }
local function WritePdf(filename, pages)
  local n = #pages
  local kids = {}
  for i = 1, n do kids[#kids + 1] = (3 + 2 * i - 1) .. " 0 R" end
  local objs = {
    "<< /Type /Catalog /Pages 2 0 R >>",
    "<< /Type /Pages /Kids [" .. table.concat(kids, " ") .. "] /Count " .. n .. " >>",
    "<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica /Encoding /WinAnsiEncoding >>",
  }
  for i, pg in ipairs(pages) do
    local page_obj = 3 + 2 * i - 1
    objs[page_obj] = "<< /Type /Page /Parent 2 0 R /MediaBox [0 0 " .. f(pg.w) .. " " .. f(pg.h) ..
      "] /Contents " .. (page_obj + 1) .. " 0 R /Resources << /Font << /F1 3 0 R >> >> >>"
    objs[page_obj + 1] = "<< /Length " .. #pg.stream .. " >>\nstream\n" .. pg.stream .. "\nendstream"
  end
  local out = { "%PDF-1.4\n%\226\227\207\211\n" }
  local offset = #out[1]
  local offsets = {}
  for i, body in ipairs(objs) do
    offsets[i] = offset
    local chunk = i .. " 0 obj\n" .. body .. "\nendobj\n"
    out[#out + 1] = chunk
    offset = offset + #chunk
  end
  local xref = { "xref\n0 " .. (#objs + 1) .. "\n0000000000 65535 f \n" }
  for i = 1, #objs do xref[#xref + 1] = string.format("%010d 00000 n \n", offsets[i]) end
  out[#out + 1] = table.concat(xref)
  out[#out + 1] = "trailer\n<< /Size " .. (#objs + 1) .. " /Root 1 0 R >>\nstartxref\n" ..
                  offset .. "\n%%EOF\n"
  local fh, err = io.open(filename, "wb")
  if not fh then return false, err end
  fh:write(table.concat(out))
  fh:close()
  return true
end

-- ------------------------------------------------------------------
-- Fenstergroesse und Zoomstufe merken, damit der Dialog beim naechsten
-- Start wieder so gross und so skaliert aufgeht wie zuletzt. Wird auch
-- bei "Abbrechen" gespeichert, sonst geht die Groesse wieder verloren.
-- ------------------------------------------------------------------
local WIN_W_DEFAULT = 520
local WIN_H_DEFAULT = 895

local function SaveWindowState(reg, dialog)
  if dialog.WindowWidth ~= nil and dialog.WindowWidth > 0 then
    reg:SetDouble("WindowWidth", dialog.WindowWidth)
  end
  if dialog.WindowHeight ~= nil and dialog.WindowHeight > 0 then
    -- Groesse so merken, wie der Anwender das Fenster gezogen hat
    reg:SetDouble("WindowHeight", dialog.WindowHeight)
  end
  local zv = dialog:GetDropDownListValue("ZoomLevel") or "Auto"
  if zv == "Auto" or zv:match("^%d+%%$") then reg:SetString("ZoomLevel", zv) end
  -- zugeklappte Bereiche des Dialogs (auch bei Abbrechen merken)
  pcall(function() reg:SetString("Collapsed", dialog:GetTextField("Collapsed") or "") end)
end

-- ------------------------------------------------------------------
-- Hauptprogramm
-- ------------------------------------------------------------------
-- ------------------------------------------------------------------
-- Massstab aus Text: "1:5", "1/5", "5" (= 1:5), "2:1", "1:2,5"  ->  Faktor Papier/Zeichnung
-- ------------------------------------------------------------------
local function ParseScale(str)
  local t = tostring(str or ""):gsub("%s", ""):gsub(",", ".")
  local a, b = t:match("^([%d%.]+)[:/]([%d%.]+)$")
  if not a then b = t:match("^([%d%.]+)$"); a = b and "1" end
  a, b = tonumber(a), tonumber(b)
  if not a or not b or a <= 0 or b <= 0 then return nil end
  return a / b
end
-- naechster Normmassstab 1:N, bei dem die Zeichnung passt (N >= noetig)
local NORM_SCALES = { 1, 1.5, 2, 2.5, 3, 4, 5, 7.5, 10, 15, 20, 25, 30, 40, 50, 75, 100, 150, 200, 250, 500, 1000 }
local function NormScaleFor(need)
  for _, n in ipairs(NORM_SCALES) do if n >= need - 1e-6 then return n end end
  return math.ceil(need)
end

-- ------------------------------------------------------------------
-- Speicherort des PDFs
-- ------------------------------------------------------------------
-- Ordner und Dateiname eines Pfads (Windows oder /)
local function SplitPath(p)
  p = tostring(p or "")
  local dir, name = p:match("^(.*[\\/])([^\\/]*)$")
  if not dir then return "", p end
  return dir, name
end
-- Name der VCarve-Datei ohne Endung (oder nil)
local function JobBaseName(job)
  for _, key in ipairs({ "Name", "FullPath", "Path", "PathName", "FileName" }) do
    local ok, v = pcall(function() return job[key] end)
    if ok and type(v) == "string" and v ~= "" then
      local _, n = SplitPath(v)
      n = n:gsub("%.[^%.]*$", "")
      if n ~= "" then return n end
    end
  end
  return nil
end
-- Ordner der VCarve-Datei (oder nil)
local function JobDir(job)
  for _, key in ipairs({ "FullPath", "Path", "PathName" }) do
    local ok, v = pcall(function() return job[key] end)
    if ok and type(v) == "string" and v:find("[\\/]") then
      local d = SplitPath(v)
      if d ~= "" then return d end
    end
  end
  return nil
end
local function WithPdfExt(p)
  p = p:gsub("^%s+", ""):gsub("%s+$", "")
  if p ~= "" and not p:lower():find("%.pdf$") then p = p .. ".pdf" end
  return p
end

-- Knopf "..." neben "Speichern unter": Windows-Dialog oeffnen, Ergebnis ins Feld schreiben
-- (VCarve ruft OnLuaButton_<Id> auf, wenn ein Knopf der Klasse "LuaButton" gedrueckt wird)
function OnLuaButton_BrowsePdf(dialog)
  local en = false
  pcall(function() en = dialog:GetRadioIndex("Lang") == 2 end)
  local function T(de, e) return en and e or de end
  local cur = ""
  pcall(function() cur = dialog:GetTextField("PdfPath") or "" end)
  local _, name = SplitPath(cur)
  if name == "" then name = T("Zeichnung.pdf", "Drawing.pdf") end
  local fd = FileDialog()
  if fd:FileSave("pdf", name, T("PDF Dateien", "PDF files") .. " (*.pdf)|*.pdf|") then
    local ok = pcall(function() dialog:UpdateTextField("PdfPath", fd.PathName) end)
    if not ok then
      DisplayMessageBox(T("Bitte den Pfad ins Feld \"Speichern unter\" eintragen:\n",
                          "Please enter the path in the \"Save as\" field:\n") .. fd.PathName)
    end
  end
  return true
end

-- Knopf "Vorschau": das PDF mit den aktuellen Einstellungen als temporaere Datei erzeugen und im
-- PDF-Programm oeffnen; der Dialog bleibt offen. export_fn wird in main() gesetzt.
local export_fn = nil
function OnLuaButton_PreviewPdf(dialog)
  if export_fn then
    local ok, err = pcall(export_fn, true)
    if not ok then DisplayMessageBox("Vorschau / Preview:\n" .. tostring(err)) end
  end
  return true
end

function main(script_path)
  diag_path = script_path .. "\\vdim_diag.txt"
  diag_lines = {}
  row_diag_done = false
  local reg = Registry("PDF_Export")
  local lang = reg:GetInt("Lang", 2)                 -- 1 = Deutsch, 2 = English (Grundwert: English)
  local function T(de, en) return (lang == 2) and en or de end

  local job = VectricJob()
  if not job.Exists then
    DisplayMessageBox(T("Kein Job geoeffnet.", "No job open."))
    return false
  end

  -- Zuletzt benutzte Fenstergroesse wiederherstellen (Standard, falls noch nichts
  -- gemerkt wurde oder ein unbrauchbar kleiner Wert in der Registry steht)
  local win_w = reg:GetDouble("WindowWidth", WIN_W_DEFAULT)
  local win_h = reg:GetDouble("WindowHeight", WIN_H_DEFAULT)
  if win_w < 300 then win_w = WIN_W_DEFAULT end
  if win_h < 300 then win_h = WIN_H_DEFAULT end

  -- Fenster nie groesser als der Bildschirm (Groesse meldet der Dialog beim letzten Oeffnen)
  local scr_w, scr_h = reg:GetInt("ScreenW", 0), reg:GetInt("ScreenH", 0)
  if scr_h > 300 then win_h = math.min(win_h, scr_h - 60) end
  if scr_w > 300 then win_w = math.min(win_w, scr_w - 40) end
  -- Hochaufloesender Bildschirm: Fenster mindestens so breit, dass die groessere Auto-Schrift Platz hat
  -- (nur die Breite – die Hoehe bleibt, wie sie zuletzt war, sonst bleibt unter zugeklappten Bereichen viel leer)
  if scr_h > 300 then
    local f = math.max(1, math.min(2, scr_h / 1100))
    local max_w = (scr_w > 300) and (scr_w - 40) or WIN_W_DEFAULT * f
    win_w = math.max(win_w, math.min(WIN_W_DEFAULT * f, max_w))
  end

  local dialog = HTML_Dialog(false, "file:" .. script_path .. "\\Vektor_PDF_".. G_version.. ".htm", win_w, win_h, G_title .. " - Version " .. VersionText())
  -- Zoom: Eintraege aus Lua (ab V13 verwirft AddDropDownList die <option> aus der Seite); gemerkten Wert danach waehlen
  local zoom_v = reg:GetString("ZoomLevel", "Auto") or "Auto"
  if not (zoom_v == "Auto" or zoom_v:match("^%d+%%$")) then zoom_v = "Auto" end
  dialog:AddDropDownList("ZoomLevel", zoom_v)
  for _, z in ipairs({ "Auto", "100%", "125%", "150%", "175%", "200%", "225%", "250%" }) do
    pcall(function() dialog:AddDropDownListValue("ZoomLevel", z) end)
  end
  pcall(function() dialog:UpdateDropDownListValue("ZoomLevel", zoom_v) end)
  dialog:AddTextField("DimApi", DIM_API and "1" or "0")       -- V13: Vectric-Masse exakt -> Ersatz (*) ausblenden
  dialog:AddTextField("ZoomInit", zoom_v)                         -- V13: Auswahl beim Start setzt der Dialog selbst
  dialog:AddRadioGroup("Lang", lang)
  dialog:AddTextField("Version", "v" .. VersionText())
  -- Zahlenfelder als Text: Komma und Punkt werden beide akzeptiert
  local function NumStr(v)                            -- Anzeige passend zur Sprache
    local str = string.format("%.3f", v)
    str = str:gsub("0+$", "")
    str = str:gsub("%.$", "")
    if lang ~= 2 then str = str:gsub("%.", ",") end
    return str
  end
  local function AddNum(id, default) dialog:AddTextField(id, NumStr(reg:GetDouble(id, default))) end
  AddNum("LineWidth", 0.3)
  AddNum("DimLineWidth", 0.25)
  AddNum("ArrowSize", 2.5)
  AddNum("Margin", 10)
  AddNum("FontSize", 3.5)
  dialog:AddCheckBox("DimAutoSize", reg:GetBool("DimAutoSize", false))
  AddNum("DimModelSize", 10)
  AddNum("DimMinFont", 2)
  dialog:AddRadioGroup("ScaleMode", reg:GetInt("ScaleMode", 1))
  dialog:AddTextField("ScaleVal", reg:GetString("ScaleVal", "1:5"))
  dialog:AddRadioGroup("Orient", reg:GetInt("Orient", 1))
  -- Papier: 1 = A4, 2 = US Letter (Standard: Letter bei Zoll-Zeichnungen)
  dialog:AddRadioGroup("Paper", reg:GetInt("Paper", (job.InMM and lang ~= 2) and 1 or 2))   -- Englisch/Zoll: Letter
  -- Quelle: 1 = Auswahl, 2 = alle sichtbaren Layer, 3 = gewaehlte Layer (wird gemerkt; Grundwert: alle sichtbaren)
  local src_def = reg:GetInt("Source", 2)
  if src_def == 1 and job.Selection.IsEmpty then src_def = 2 end   -- nichts ausgewaehlt: alle sichtbaren
  dialog:AddRadioGroup("Source", src_def)
  -- Layerliste fuer die Auswahl im Dialog: "1:Name" (sichtbar) bzw. "0:Name" (ausgeblendet)
  local layer_items = {}
  pcall(function()
    local lm = job.LayerManager
    local lpos = lm:GetHeadPosition()
    while lpos ~= nil do
      local layer
      layer, lpos = lm:GetNext(lpos)
      local n = LayerName(layer)
      -- interne Werkzeugweg-Layer von VCarve (z. B. "Werkzeugweg-Vorschauen") nicht anbieten:
      -- sie enthalten nur Werkzeugweg-Objekte und keine Vektoren
      local objs, tp = 0, 0
      pcall(function()
        local opos = layer:GetHeadPosition()
        while opos ~= nil do
          local obj
          obj, opos = layer:GetNext(opos)
          objs = objs + 1
          local ok, cn = pcall(function() return obj.ClassName end)
          if ok and type(cn) == "string" and cn:find("Toolpath") then tp = tp + 1 end
        end
      end)
      local printable = not (objs > 0 and tp == objs)
      local ln = n:lower()
      if ln:find("werkzeugweg") or ln:find("toolpath") then printable = false end
      if n ~= "" and printable then
        layer_items[#layer_items + 1] = (layer.Visible and "1:" or "0:") .. n:gsub("|", "/")
      end
    end
  end)
  dialog:AddTextField("LayerList", table.concat(layer_items, "|"))
  dialog:AddTextField("LayerSel", reg:GetString("LayerSel", ""))
  dialog:AddTextField("LayerStyle", reg:GetString("LayerStyle", ""))
  -- immer nur ein Bereich offen; erster Start: "Linien", der Rest zeigt seine Zusammenfassung
  dialog:AddTextField("Collapsed", reg:GetString("Collapsed", "vectors,dims,labels,page,file"))
  -- zugeklappte Bereiche, z. B. "labels,page"
  dialog:AddRadioGroup("SheetMode", reg:GetInt("SheetMode", 2))       -- Grundwert: alle Seiten
  dialog:AddCheckBox("DrawBorder", reg:GetBool("DrawBorder", false))
  dialog:AddCheckBox("DimAuto", reg:GetBool("DimAuto", false))   -- Grundwert: nur Vectric-Bemassung (Auto aus)
  dialog:AddCheckBox("VDimOff", reg:GetBool("VDimOff", false))
  dialog:AddCheckBox("DimSubst", reg:GetBool("DimSubst", false))   -- nicht lesbare Vectric-Masse ersetzen (*)
  -- Haken "Bemassung" (an = Vectric-/Autobemassung ins PDF); frueher umgekehrt "Bemassung ausblenden" (DimHide),
  -- davor Auto aus + Vectric aus
  local old_hide = reg:GetBool("DimHide", (not reg:GetBool("DimAuto", false)) and reg:GetBool("VDimOff", false))
  dialog:AddCheckBox("DimOn", reg:GetBool("DimOn", not old_hide))
  dialog:AddCheckBox("DimOverall", reg:GetBool("DimOverall", true))
  dialog:AddCheckBox("DimOverallIn", reg:GetBool("DimOverallIn", false))
  dialog:AddCheckBox("DimEach", reg:GetBool("DimEach", false))
  dialog:AddCheckBox("DimEachIn", reg:GetBool("DimEachIn", false))
  dialog:AddCheckBox("DimEachOut", reg:GetBool("DimEachOut", false))   -- Einzelmasse ausserhalb (vorne/links)
  dialog:AddRadioGroup("GroupMode", reg:GetInt("GroupMode", 1))   -- Gruppen: 1 auslassen, 2 als Ganzes, 3 einzeln
  dialog:AddCheckBox("DimCircle", reg:GetBool("DimCircle", true))
  dialog:AddCheckBox("DimPoly", reg:GetBool("DimPoly", false))
  AddNum("MinDim", 25)
  dialog:AddCheckBox("DimRadius", reg:GetBool("DimRadius", false))
  dialog:AddCheckBox("DimRadiusOnce", reg:GetBool("DimRadiusOnce", true))
  dialog:AddCheckBox("DimRadiusIn", reg:GetBool("DimRadiusIn", false))
  dialog:AddCheckBox("DimAngle", reg:GetBool("DimAngle", false))
  -- Reihenbemassung: Haken an/aus, Art 1 steigend / 2 Kette (frueher eine Auswahl "RowDim" 1 aus, 2 steigend, 3 Kette)
  local old_row = reg:GetInt("RowDim", 1)
  dialog:AddCheckBox("RowOn", reg:GetBool("RowOn", old_row > 1))
  dialog:AddRadioGroup("RowType", reg:GetInt("RowType", (old_row == 3) and 2 or 1))
  dialog:AddCheckBox("RowHolesOnce", reg:GetBool("RowHolesOnce", false))   -- Bohrungen nur unten/links
  dialog:AddCheckBox("RowPerPart", reg:GetBool("RowPerPart", false))       -- Reihenbemassung je Teil
  dialog:AddRadioGroup("RowRef", reg:GetInt("RowRef", 1))   -- Bezug: 1 Loecher, 2 Linien, 3 beide
  dialog:AddRadioGroup("DimColor", reg:GetInt("DimColor", 1))
  dialog:AddCheckBox("DimTextInline", reg:GetBool("DimTextInline", true))
  dialog:AddCheckBox("ShowScale", reg:GetBool("ShowScale", true))
  dialog:AddTextField("Title", reg:GetString("Title", ""))
  dialog:AddTextField("Note", "")
  -- Speichern unter: zuletzt benutzter Ordner + Name der VCarve-Datei
  -- (nur der Ordner wird gemerkt, damit eine neue Zeichnung nicht das alte PDF ueberschreibt)
  do
    local dir = reg:GetString("PdfDir", "")
    if dir == "" then dir = JobDir(job) or "" end
    if dir == "" then                       -- noch nichts bekannt: Dokumente-Ordner vorschlagen
      local ok, home = pcall(function() return os.getenv("USERPROFILE") end)
      if ok and type(home) == "string" and home ~= "" then dir = home .. "\\Documents\\" end
    end
    local base = JobBaseName(job)
    local _, last_name = SplitPath(reg:GetString("PdfLast", ""))
    local name = base and (base .. ".pdf") or last_name
    if name == "" then name = T("Zeichnung.pdf", "Drawing.pdf") end
    local path = (dir ~= "" and name ~= "") and (dir .. name) or ""
    if reg:GetBool("PdfEmpty", false) then path = "" end   -- Feld war zuletzt leer: leer lassen
    dialog:AddTextField("PdfPath", path)
    dialog:AddTextField("PdfAsk", (path == "") and "1" or "0")   -- "1" = Feld ist leer (vom Dialog gesetzt)
  end

  dialog:AddTextField("ScrW", "")
  dialog:AddTextField("ScrH", "")
  dialog:AddTextField("FitIn", "")
  dialog:AddTextField("FitNeed", "")
  -- Export als Funktion: laeuft nach OK (preview = false) und beim Knopf "Vorschau" (preview = true,
  -- der Dialog ist dann noch offen)
  local function Export(preview)
  diag_lines = {}
  row_diag_done = false

  lang = dialog:GetRadioIndex("Lang")
  reg:SetInt("Lang", lang)
  local bad = {}
  local function GetNum(id)                           -- "0,5" und "0.5" -> 0.5
    local t = (dialog:GetTextField(id) or ""):gsub("%s", "")
    t = t:gsub(",", ".")
    local v = tonumber(t)
    if v == nil then
      local names = {
        LineWidth    = T("Linienstaerke", "Line width"),
        DimLineWidth = T("Linienstaerke Bemassung", "Dimension line width"),
        ArrowSize    = T("Pfeilgroesse", "Arrow size"),
        Margin       = T("Rand", "Margin"),
        FontSize     = T("Schriftgroesse", "Font size"),
        DimModelSize = T("Bemassung in der Zeichnung", "Dimension size in drawing"),
        DimMinFont   = T("Mindest-Schriftgroesse", "Minimum font size"),
        MinDim       = T("Einzelmasse ab", "Min. size"),
      }
      bad[#bad + 1] = names[id] or id
      v = 0
    end
    return v
  end
  local line_mm     = GetNum("LineWidth")
  local dim_line_mm = GetNum("DimLineWidth")
  local arrow_mm    = GetNum("ArrowSize")
  local vec_color   = 6                                   -- Linien immer in der Layerfarbe
  local margin_mm   = GetNum("Margin")
  local font_mm     = GetNum("FontSize")
  local dim_autosize = dialog:GetCheckBox("DimAutoSize")     -- Bemassungsgroesse folgt dem Massstab
  local dim_model_mm = GetNum("DimModelSize")                -- Schrifthoehe in der Zeichnung (mm)
  local dim_min_mm   = GetNum("DimMinFont")                  -- kleinste Schrift auf dem Papier (mm)
  local scale_mode  = dialog:GetRadioIndex("ScaleMode")      -- 1 = A4, 2 = 1:1, 3 = Massstab frei (auf A4)
  local scale_txt   = (dialog:GetTextField("ScaleVal") or ""):gsub("^%s+", ""):gsub("%s+$", "")
  local scale_factor = ParseScale(scale_txt)                 -- Papier / Zeichnung, z. B. 0.2 bei 1:5
  local orient      = dialog:GetRadioIndex("Orient")         -- 1 = automatisch, 2 = hoch, 3 = quer
  local paper       = dialog:GetRadioIndex("Paper")          -- 1 = A4, 2 = US Letter
  if paper ~= 2 then paper = 1 end
  local PAPER_W, PAPER_H = 595.28, 841.89                    -- Hochformat in pt
  if paper == 2 then PAPER_W, PAPER_H = 612, 792 end         -- 8,5 x 11 Zoll
  local pname = (paper == 2) and "Letter" or "A4"
  local source      = dialog:GetRadioIndex("Source")
  local selected_only = source == 1
  local layer_sel   = dialog:GetTextField("LayerSel") or ""
  local layer_style = ""
  pcall(function() layer_style = dialog:GetTextField("LayerStyle") or "" end)
  local sheet_mode  = dialog:GetRadioIndex("SheetMode")     -- 1 = aktuelle Seite, 2 = alle Seiten
  local draw_border = dialog:GetCheckBox("DrawBorder")
  local dim_overall = dialog:GetCheckBox("DimOverall")
  local overall_in  = dialog:GetCheckBox("DimOverallIn")   -- Gesamtmasse innen (durchs Teil)
  local dim_each    = dialog:GetCheckBox("DimEach")
  local each_in     = dialog:GetCheckBox("DimEachIn")      -- Masse jedes Vektors innen
  local each_out    = dialog:GetCheckBox("DimEachOut") and not each_in   -- ausserhalb der Zeichnung, vorne/links
  local group_mode  = dialog:GetRadioIndex("GroupMode")    -- 1 auslassen, 2 als Ganzes, 3 einzeln
  if group_mode ~= 2 and group_mode ~= 3 then group_mode = 1 end
  local dim_circle  = dialog:GetCheckBox("DimCircle")
  local dim_poly    = dialog:GetCheckBox("DimPoly")
  local min_dim_mm  = GetNum("MinDim")
  if #bad > 0 then
    DisplayMessageBox(T("Bitte gueltige Zahlen eingeben (Komma oder Punkt): ",
                        "Please enter valid numbers (comma or point): ") .. table.concat(bad, ", "))
    return false
  end
  local dim_radius  = dialog:GetCheckBox("DimRadius")
  local radius_once = dialog:GetCheckBox("DimRadiusOnce")
  local radius_in   = dialog:GetCheckBox("DimRadiusIn")
  local dim_angle   = dialog:GetCheckBox("DimAngle")
  local row_on      = dialog:GetCheckBox("RowOn")          -- Reihenbemassung an
  local row_type    = dialog:GetRadioIndex("RowType")      -- 1 steigend, 2 Kette
  local row_holes_once = dialog:GetCheckBox("RowHolesOnce") -- runde Bohrungen nur unten/links (nicht aufteilen)
  local row_per_part = dialog:GetCheckBox("RowPerPart")     -- jedes Teil eigene Reihe ab seiner Ecke
  if row_type ~= 2 then row_type = 1 end
  local row_mode    = (not row_on) and 1 or ((row_type == 2) and 3 or 2)   -- 1 aus, 2 steigend, 3 Kette
  local row_ref     = dialog:GetRadioIndex("RowRef")       -- 1 Loecher, 2 gerade Linien, 3 beide
  if row_ref ~= 2 and row_ref ~= 3 then row_ref = 1 end
  local dim_auto    = dialog:GetCheckBox("DimAuto")
  vdims_off         = dialog:GetCheckBox("VDimOff")          -- Vectric-Bemassungen nicht ins PDF
  subst_on          = dialog:GetCheckBox("DimSubst")         -- nicht lesbare Vectric-Masse ersetzen (*)
  local dim_on      = dialog:GetCheckBox("DimOn")            -- Vectric-/Autobemassung an
  local dim_hide    = not dim_on                             -- aus: keine Vectric-/Autobemassung ins PDF
  local dim_layer   = ""                   -- individuelle Bemassung ausgebaut (Branch individ_bem)
  local hide_dims   = false
  local dim_color   = dialog:GetRadioIndex("DimColor")   -- 1 schwarz, 2 blau, 3 rot, 4 gruen, 5 grau
  local text_inline = dialog:GetCheckBox("DimTextInline") -- Masszahl in der Masslinie (wie Vectric)
  local show_scale  = dialog:GetCheckBox("ShowScale")
  local title       = dialog:GetTextField("Title") or ""
  local note        = dialog:GetTextField("Note") or ""
  local pdf_path    = WithPdfExt(dialog:GetTextField("PdfPath") or "")   -- leer = Windows-Dialog
  -- VCarve liefert fuer ein geleertes Feld u. U. den alten Wert -> der Dialog meldet "leer" eigens
  local pdf_ask = ""
  pcall(function() pdf_ask = dialog:GetTextField("PdfAsk") or "" end)
  if pdf_ask == "1" then pdf_path = "" end
  if not preview then reg:SetBool("PdfEmpty", pdf_path == "") end                  -- leeres Feld merken (naechstes Mal wieder leer)

  reg:SetDouble("LineWidth", line_mm)
  reg:SetDouble("DimLineWidth", dim_line_mm)
  reg:SetDouble("ArrowSize", arrow_mm)
  reg:SetDouble("Margin", margin_mm)
  reg:SetDouble("FontSize", font_mm)
  reg:SetBool("DimAutoSize", dim_autosize)
  reg:SetDouble("DimModelSize", dim_model_mm)
  reg:SetDouble("DimMinFont", dim_min_mm)
  reg:SetInt("ScaleMode", scale_mode)
  reg:SetString("ScaleVal", scale_txt)
  if scale_mode == 3 and not scale_factor then
    DisplayMessageBox(T("Bitte einen Massstab eintragen, z. B. 1:5 oder 2:1.",
                        "Please enter a scale, e.g. 1:5 or 2:1."))
    return false
  end
  reg:SetInt("Orient", orient)
  reg:SetInt("Paper", paper)
  reg:SetInt("SheetMode", sheet_mode)
  reg:SetBool("DrawBorder", draw_border)
  reg:SetBool("DimOverall", dim_overall)
  reg:SetBool("DimOverallIn", overall_in)
  reg:SetBool("DimEach", dim_each)
  reg:SetBool("DimEachIn", each_in)
  reg:SetBool("DimEachOut", each_out)
  reg:SetInt("GroupMode", group_mode)
  reg:SetBool("DimCircle", dim_circle)
  reg:SetBool("DimPoly", dim_poly)
  reg:SetDouble("MinDim", min_dim_mm)
  reg:SetBool("DimRadius", dim_radius)
  reg:SetBool("DimRadiusOnce", radius_once)
  reg:SetBool("DimRadiusIn", radius_in)
  reg:SetBool("DimAngle", dim_angle)
  reg:SetBool("RowOn", row_on)
  reg:SetInt("RowType", row_type)
  reg:SetBool("RowHolesOnce", row_holes_once)
  reg:SetBool("RowPerPart", row_per_part)
  reg:SetInt("RowRef", row_ref)
  reg:SetBool("DimAuto", dim_auto)
  reg:SetBool("VDimOff", vdims_off)
  reg:SetBool("DimSubst", subst_on)
  reg:SetBool("DimOn", dim_on)
  if dim_hide then                  -- ausgeblendet: Regler-Stellung bleibt gemerkt, gedruckt wird nichts
    dim_auto, vdims_off = false, true       -- Reihenbemassung bleibt davon unabhaengig
  end
  local dim_ordinate = row_mode > 1        -- eigener Schalter, unabhaengig von der Autobemassung

  if not dim_auto then              -- Autobemassung aus: alle automatischen Masse aus (Haekchen bleiben gemerkt)
    dim_overall, dim_each, dim_poly, dim_radius, dim_angle, dim_circle = false, false, false, false, false, false
  end
  reg:SetInt("DimColor", dim_color)
  reg:SetBool("DimTextInline", text_inline)
  reg:SetBool("ShowScale", show_scale)
  reg:SetString("Title", title)
  reg:SetInt("Source", source)
  reg:SetString("LayerSel", layer_sel)
  reg:SetString("LayerStyle", layer_style)
  -- Linienart und Staerke je Layer: { [NormName] = { kind = 1..5, mm = Staerke oder nil } }
  -- kind: 1 durchgezogen, 2 gestrichelt, 3 strichpunktiert, 4 gepunktet, 5 Strich-Zweipunkt
  local layer_styles, used_styles = {}, {}
  for e in (layer_style .. "|"):gmatch("([^|]*)|") do
    local n, k, w = e:match("^(.*)=(%d):([%d%.,]*)$")
    if n and n ~= "" then
      local mm = tonumber((w:gsub(",", ".")))
      if mm and (mm <= 0 or mm > 10) then mm = nil end
      local kind = tonumber(k) or 1
      if kind < 1 or kind > 5 then kind = 1 end
      if kind > 1 or mm then
        layer_styles[NormName(n)] = { kind = kind, mm = mm }
      end
    end
  end

  -- gewaehlte Layer
  local layer_filter, layer_count = nil, 0
  if source == 3 then
    layer_filter = {}
    for n in (layer_sel .. "|"):gmatch("([^|]*)|") do
      if n ~= "" then layer_filter[NormName(n)] = true; layer_count = layer_count + 1 end
    end
    if layer_count == 0 then
      DisplayMessageBox(T("Bitte mindestens einen Layer ankreuzen.", "Please tick at least one layer."))
      return false
    end
  end

  if line_mm <= 0 or font_mm <= 0 then
    DisplayMessageBox(T("Linienstaerke und Schriftgroesse muessen groesser als 0 sein.",
                        "Line width and font size must be greater than 0."))
    return false
  end
  if selected_only and job.Selection.IsEmpty then
    DisplayMessageBox(T("Es sind keine Vektoren ausgewaehlt.", "No vectors are selected."))
    return false
  end

  local in_mm   = job.InMM
  local unit_pt = in_mm and MM or 72
  local seg_len = in_mm and 0.2 or 0.008
  local function fmt(v)
    if in_mm then
      local s = string.format("%.1f", v):gsub("%.0$", "")
      if lang == 2 then return s end                 -- English: Dezimalpunkt
      return (s:gsub("%.", ","))
    end
    return string.format('%.3f"', v)
  end
  -- Zahl aus der Vectric-Bemassung so uebernehmen, wie VCarve sie zeigt (alle Nachkommastellen);
  -- nur das Dezimalzeichen nach der Sprache, bei Zoll mit "
  local function vnum(s)
    s = s:gsub(",", ".")
    if lang ~= 2 then s = s:gsub("%.", ",") end
    if not in_mm then s = s .. '"' end
    return s
  end
  local function fmtAng(deg)                           -- Winkel mit Gradzeichen
    local s = string.format("%.1f", deg):gsub("%.0$", "")
    if lang ~= 2 then s = s:gsub("%.", ",") end
    return s .. "\194\176"
  end

  -- Konturen
  skipped = 0
  skipped_dims = 0
  vdim_ok, vdim_unsure, snap_verts, snap_segs = 0, 0, nil, nil
  layer_color_ok, layer_color_fail, layer_color_diag = 0, 0, nil
  straight_bez = 0
  bezier_fallback = 0
  bezier_info = nil
  local sheet_list, active_id = JobSheets(job)
  known_sheets = sheet_list
  local active_key = SheetKey(active_id)
  local contours, dim_lines, dim_info = CollectContours(job, selected_only, dim_layer, layer_filter)
  if hide_dims then dim_lines = {} end      -- Hilfslinien bleiben trotzdem aus der Zeichnung
  if #contours == 0 then
    DisplayMessageBox(T("Keine Vektoren gefunden.", "No vectors found."))
    return false
  end
  -- Eine PDF-Seite aus Konturen, Hilfslinien und Titel erzeugen
  local function RenderPage(contours, dim_lines, title)
    local paths = {}
    local minx, miny, maxx, maxy = math.huge, math.huge, -math.huge, -math.huge
    for _, c in ipairs(contours) do
      local p = ContourToPath(c.contour, seg_len)
      p.group = c.in_group or nil              -- Kennung der Gruppe (nil = nicht gruppiert)
      p.in_group = (c.in_group and group_mode ~= 3) and true or false   -- "einzeln": wie ungruppiert
      p.color = c.color
      paths[#paths + 1] = p
      minx = math.min(minx, p.minx); miny = math.min(miny, p.miny)
      maxx = math.max(maxx, p.maxx); maxy = math.max(maxy, p.maxy)
    end
    local vminx, vminy, vmaxx, vmaxy = minx, miny, maxx, maxy   -- nur Vektoren

    -- Vectric-Masse, die sich gegenseitig ueberlagern (z. B. Gesamtmass auf derselben Hoehe wie
    -- zwei Einzelmasse), auseinanderruecken: das kuerzere bleibt, das laengere rueckt eine Spur
    -- nach aussen (weg vom Bauteil). Die Masshilfslinien folgen automatisch (Messpunkte p1/p2).
    do
      local fs0 = font_mm * MM
      local s0
      if scale_mode == 2 then s0 = unit_pt
      elseif scale_mode == 3 then s0 = unit_pt * scale_factor
      else
        local w0, h0 = math.max(vmaxx - vminx, 1e-9), math.max(vmaxy - vminy, 1e-9)
        local pw, ph = PAPER_H, PAPER_W
        if not ((orient == 3) or (orient ~= 2 and w0 > h0)) then pw, ph = ph, pw end
        s0 = math.min((pw - 2 * margin_mm * MM - 20 * MM) / w0, (ph - 2 * margin_mm * MM - 30 * MM) / h0)
      end
      if s0 and s0 > 0 then
        local lane_m = (fs0 + 2.5 * MM) / s0                  -- Spurabstand in Zeichnungseinheiten
        local cx, cy = (vminx + vmaxx) / 2, (vminy + vmaxy) / 2
        local function sep(horiz)
          local list = {}
          for _, l in ipairs(dim_lines) do
            if not l.angle and not l.radius then
              local dx, dy = math.abs(l[3] - l[1]), math.abs(l[4] - l[2])
              local is_h = dy < 1e-6 * math.max(1, dx)
              local is_v = dx < 1e-6 * math.max(1, dy)
              if (horiz and is_h and dx > 0) or ((not horiz) and is_v and dy > 0) then
                local a = horiz and math.min(l[1], l[3]) or math.min(l[2], l[4])
                local b = horiz and math.max(l[1], l[3]) or math.max(l[2], l[4])
                local eps = 0.01 * (b - a)            -- Massketten (gemeinsamer Endpunkt) gelten nicht als Ueberlappung
                local pos = horiz and l[2] or l[1]
                -- Richtung nach aussen: weg von den Messpunkten bzw. von der Mitte der Zeichnung
                local ref = horiz and cy or cx
                if l.p1 and l.p2 then ref = horiz and (l.p1[2] + l.p2[2]) / 2 or (l.p1[1] + l.p2[1]) / 2 end
                local out = (pos >= ref) and 1 or -1
                list[#list + 1] = { l = l, len = b - a, lo = a + eps, hi = b - eps, pos = pos, out = out }
              end
            end
          end
          table.sort(list, function(p, q) return p.len < q.len end)   -- kurze zuerst, die bleiben
          local done = {}
          for _, it in ipairs(list) do
            for _ = 1, 10 do
              local hit = false
              for _, q in ipairs(done) do
                -- nur wenn dieses (laengere) Mass das andere ganz umschliesst (Gesamtmass ueber Einzelmassen)
                -- und beide vom Bauteil aus auf dieselbe Seite zeigen; Masse verschiedener Teile bleiben liegen
                local nested = it.lo <= q.lo + 0.02 * (q.hi - q.lo) and it.hi >= q.hi - 0.02 * (q.hi - q.lo)
                if nested and it.out == q.out and math.abs(it.pos - q.pos) < lane_m * 0.95 then hit = true; break end
              end
              if not hit then break end
              it.pos = it.pos + it.out * lane_m
            end
            if horiz then it.l[2], it.l[4] = it.pos, it.pos else it.l[1], it.l[3] = it.pos, it.pos end
            done[#done + 1] = it
          end
        end
        sep(true); sep(false)
      end
    end

    for _, l in ipairs(dim_lines) do                              -- Platz fuer manuelle Masse
      minx = math.min(minx, l[1], l[3]); miny = math.min(miny, l[2], l[4])
      maxx = math.max(maxx, l[1], l[3]); maxy = math.max(maxy, l[2], l[4])
      if l.angle then
        local rr = l.vr or 0                                      -- Vectric-Winkel: ganzer Massbogen
        minx = math.min(minx, l.vx - rr); miny = math.min(miny, l.vy - rr)
        maxx = math.max(maxx, l.vx + rr); maxy = math.max(maxy, l.vy + rr)
      end
    end

    local border = nil
    if draw_border then
      local mok, mb = pcall(MaterialBlock)
      if not mok or mb == nil then
        DisplayMessageBox(T("Materialumriss konnte nicht gelesen werden.", "Could not read the material outline."))
        return false
      end
      local box = mb.MaterialBox
      border = { box.MinX, box.MinY, box.MaxX, box.MaxY }
      minx = math.min(minx, box.MinX); miny = math.min(miny, box.MinY)
      maxx = math.max(maxx, box.MaxX); maxy = math.max(maxy, box.MaxY)
    end
    local w, h = math.max(maxx - minx, 1e-9), math.max(maxy - miny, 1e-9)

    -- Platz fuer Bemassung und Titel reservieren
    local fs     = font_mm * MM
    local tfs    = fs                     -- Titel, Notiz, Fusszeile: immer die eingestellte Groesse
    local dim_k  = 1                      -- Faktor fuer Pfeile (Bemassung mit Massstab skaliert)
    local margin = margin_mm * MM
    local dim_res = (dim_overall or dim_each or dim_poly) and (8 * MM + 2 * fs) or 0
    local lines = 0
    if title ~= "" then lines = lines + 1.4 end
    if note  ~= "" then lines = lines + 1 end
    local title_res = lines > 0 and (lines * fs * 1.5 + 3 * MM) or 0
    local foot_res  = show_scale and (fs * 1.5) or 0

    -- Seitenaufteilung; res = Platz fuer Masse links und unten (wird bei Bedarf vergroessert)
    local page_w, page_h, scale, offx, offy
    -- Radius-Beschriftungen ("R ..." mit Pfeil von aussen) brauchen rechts/oben Platz
    local has_r = dim_radius or dim_circle
    for _, l in ipairs(dim_lines) do if l.radius or l.vsw then has_r = true end end
    local rres = has_r and (TextWidth("R 000.000\"", fs) + 8 * MM) or 0
    local too_big = nil                  -- Massstab frei: passt nicht auf A4 -> noetiger Massstab 1:N
    local function Layout(res)
      if scale_mode == 2 then
        scale  = unit_pt
        page_w = w * scale + 2 * margin + res + rres
        page_h = h * scale + 2 * margin + res + title_res + foot_res + rres
      elseif scale_mode == 3 then
        -- fester Massstab auf A4; bei "automatisch" die Ausrichtung, in die es passt
        scale = unit_pt * scale_factor
        local function room(pw, ph)
          return pw - 2 * margin - res - rres, ph - 2 * margin - res - title_res - foot_res - rres
        end
        local function fits(pw, ph)
          local aw, ah = room(pw, ph)
          return w * scale <= aw + 0.01 and h * scale <= ah + 0.01
        end
        local P, L = { PAPER_W, PAPER_H }, { PAPER_H, PAPER_W }
        local first = ((orient == 3) or (orient ~= 2 and w > h)) and L or P
        local other = (first == L) and P or L
        local pick = first
        if orient == 1 and not fits(first[1], first[2]) and fits(other[1], other[2]) then pick = other end
        page_w, page_h = pick[1], pick[2]
        too_big = nil
        if not fits(page_w, page_h) then
          -- groesster Massstab, der noch passt (beste Ausrichtung, falls automatisch)
          local best = 0
          for _, pg in ipairs((orient == 1) and { P, L } or { pick }) do
            local aw, ah = room(pg[1], pg[2])
            best = math.max(best, math.min(aw / w, ah / h))
          end
          too_big = (best > 0) and NormScaleFor(unit_pt / best) or nil
        end
      else
        page_w, page_h = PAPER_W, PAPER_H
        local landscape = (orient == 3) or (orient ~= 2 and w > h)
        if landscape then page_w, page_h = page_h, page_w end
        scale = math.min((page_w - 2 * margin - res - rres) / w,
                         (page_h - 2 * margin - res - title_res - foot_res - rres) / h)
      end
      local area_x = margin + res
      local area_y = margin + res + foot_res
      local area_w = page_w - margin - area_x - rres
      local area_h = page_h - margin - title_res - area_y - rres
      offx = area_x + (area_w - w * scale) / 2
      offy = area_y + (area_h - h * scale) / 2
    end
    local function tx(x) return offx + (x - minx) * scale end
    local function ty(y) return offy + (y - miny) * scale end

    -- Bemassungsgroesse an den Massstab anpassen: Schrifthoehe in der Zeichnung * Massstab,
    -- begrenzt auf [Mindestgroesse, eingestellte Schriftgroesse]. Pfeile und Abstaende folgen.
    if dim_autosize and dim_model_mm and dim_model_mm > 0 then
      local unit_mm = in_mm and 1 or 25.4                      -- mm je Zeichnungseinheit
      for _ = 1, 2 do                                          -- Platzbedarf haengt von der Schrift ab
        Layout(dim_res)
        local paper = dim_model_mm / unit_mm * scale
        local lo = math.max(0.5, math.min(dim_min_mm or 2, font_mm)) * MM
        local nfs = math.max(lo, math.min(font_mm * MM, paper))
        dim_k = nfs / (font_mm * MM)
        fs = nfs
        dim_res = (dim_overall or dim_each or dim_poly) and (8 * MM + 2 * fs) or 0
        if has_r then rres = TextWidth("R 000.000\"", fs) + 8 * MM end
      end
    end

    -- Lineare Masse planen: jede Masslinie bekommt eine eigene Spur, damit keine
    -- Masslinie und keine Zahl auf einer anderen liegt
    local near = 5 * MM                  -- Abstand Einzelmasse
    local far  = near + 2 * fs + 3 * MM  -- Abstand Gesamtmasse (mindestens)
    local lane = fs + 2.5 * MM           -- Abstand zwischen zwei Masslinien

    -- Gerade Stuecke eines Pfads (Modellkoordinaten), fuer Innenmasse
    local function PathSegs(p)
      if p._isegs then return p._isegs end
      local out, sx, sy, lx, ly = {}, nil, nil, nil, nil
      for _, cmd in ipairs(p.cmds) do
        local k = cmd[1]
        if k == "m" then
          sx, sy, lx, ly = cmd[2], cmd[3], cmd[2], cmd[3]
        elseif k == "l" then
          out[#out + 1] = { lx, ly, cmd[2], cmd[3] }; lx, ly = cmd[2], cmd[3]
        elseif k == "c" then
          local px, py = lx, ly
          for i = 1, 16 do
            local t = i / 16
            local a, b, c, e = (1 - t) ^ 3, 3 * (1 - t) ^ 2 * t, 3 * (1 - t) * t * t, t ^ 3
            local qx = a * lx + b * cmd[2] + c * cmd[4] + e * cmd[6]
            local qy = a * ly + b * cmd[3] + c * cmd[5] + e * cmd[7]
            out[#out + 1] = { px, py, qx, qy }; px, py = qx, qy
          end
          lx, ly = cmd[6], cmd[7]
        elseif k == "h" and sx then
          out[#out + 1] = { lx, ly, sx, sy }; lx, ly = sx, sy
        end
      end
      p._isegs = out
      return out
    end
    -- aeusserste Schnittpunkte einer waagrechten (horiz) bzw. senkrechten Linie bei v
    local function Span(plist, horiz, v)
      local lo, hi = nil, nil
      for _, p in ipairs(plist) do
        for _, sg in ipairs(PathSegs(p)) do
          local a1, b1, a2, b2 = sg[1], sg[2], sg[3], sg[4]           -- x,y / x,y
          if not horiz then a1, b1, a2, b2 = sg[2], sg[1], sg[4], sg[3] end
          if (b1 - v) * (b2 - v) <= 0 and b1 ~= b2 then
            local a = a1 + (v - b1) / (b2 - b1) * (a2 - a1)
            if lo == nil or a < lo then lo = a end
            if hi == nil or a > hi then hi = a end
          end
        end
      end
      return lo, hi
    end
    -- Lage fuer ein Innenmass: dort, wo das Teil am breitesten (bzw. hoechsten) ist.
    -- Waagrechte Masse bevorzugt im oberen, senkrechte im linken Bereich,
    -- damit sich die beiden Zahlen in der Mitte nicht treffen.
    local function InnerPos(plist, v0, v1, horiz)
      local fr = horiz and { 0.7, 0.75, 0.65, 0.8, 0.6, 0.85, 0.55, 0.5, 0.9, 0.45, 0.4 }
                        or { 0.3, 0.25, 0.35, 0.2, 0.4, 0.15, 0.45, 0.5, 0.1, 0.55, 0.6 }
      local best, bv, blo, bhi = -1, nil, nil, nil
      for _, t in ipairs(fr) do
        local v = v0 + (v1 - v0) * t
        local lo, hi = Span(plist, horiz, v)
        if lo and hi - lo > best * 1.001 + 1e-9 then best, bv, blo, bhi = hi - lo, v, lo, hi end
      end
      return bv, blo, bhi
    end
    -- Vectric-Bemassungen als feste Hindernisse (Seitenkoordinaten)
    -- (erst nach Layout() aufrufen - braucht tx/ty)
    local vfix_h, vfix_v, vfix_s = {}, {}, {}
    local function BuildVfix()
      vfix_h, vfix_v, vfix_s = {}, {}, {}
      local tolv = 0.01
      for _, l in ipairs(dim_lines or {}) do
        if not l.angle then
          local x1, y1, x2, y2 = tx(l[1]), ty(l[2]), tx(l[3]), ty(l[4])
          local len = math.sqrt((l[3] - l[1]) ^ 2 + (l[4] - l[2]) ^ 2)
          local lab = fmt(len)
          local tw = TextWidth(lab, fs)
          if math.abs(y2 - y1) < tolv * math.max(1, math.abs(x2 - x1)) then
            local a, b = math.min(x1, x2), math.max(x1, x2)
            vfix_h[#vfix_h + 1] = { a = a, b = b, line = (y1 + y2) / 2, label = lab,
                                    lo = math.min(a, (a + b) / 2 - tw / 2) - 1 * MM,
                                    hi = math.max(b, (a + b) / 2 + tw / 2) + 1 * MM }
          elseif math.abs(x2 - x1) < tolv * math.max(1, math.abs(y2 - y1)) then
            local a, b = math.min(y1, y2), math.max(y1, y2)
            vfix_v[#vfix_v + 1] = { a = a, b = b, line = (x1 + x2) / 2, label = lab,
                                    lo = math.min(a, (a + b) / 2 - tw / 2) - 1 * MM,
                                    hi = math.max(b, (a + b) / 2 + tw / 2) + 1 * MM }
          end
          vfix_s[#vfix_s + 1] = { x1, y1, x2, y2 }
        end
      end
    end
    local rres_base = nil                  -- Reserve oben/rechts ohne Reihen-/Einzelmasse (fuer PlanDims)
    local function PlanDims()
      BuildVfix()
      local hs, vs, cs, ls, ins = {}, {}, {}, {}, {}
      local hs_t, vs_r = {}, {}            -- Einzelmasse oben bzw. rechts (bei Reihenbemassung aufgeteilt)
      local midx, midy = (vminx + vmaxx) / 2, (vminy + vmaxy) / 2
      local arrow_pt = ((arrow_mm and arrow_mm > 0) and arrow_mm * MM or 2.5 * MM) * dim_k
      local function item(a, b, ref, line, label)
        local tw, mid = TextWidth(label, fs), (a + b) / 2
        if b - a < 2 * arrow_pt + tw + 2 * MM then     -- schmal: Pfeile aussen, Zahl links/unten daneben
          local e = arrow_pt + 2 * MM
          return { a = a, b = b, ref = ref, line = line, label = label,
                   lo = a - e - 1.5 * MM - tw - 1 * MM, hi = b + e + 1 * MM }
        end
        return { a = a, b = b, ref = ref, line = line, label = label,
                 lo = math.min(a, mid - tw / 2) - 1 * MM, hi = math.max(b, mid + tw / 2) + 1 * MM }
      end
      -- gerades Stueck bemassen: waagrecht/senkrecht in Spuren, schraeg parallel daneben
      local function StraightDim(s, min_len, tol)
        local x1, y1, x2, y2 = s[1], s[2], s[3], s[4]
        local len = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
        if len < min_len or len <= tol then return end
        if math.abs(y2 - y1) < tol then
          hs[#hs + 1] = item(tx(math.min(x1, x2)), tx(math.max(x1, x2)), ty(y1), ty(y1) - near, fmt(len))
        elseif math.abs(x2 - x1) < tol then
          vs[#vs + 1] = item(ty(math.min(y1, y2)), ty(math.max(y1, y2)), tx(x1), tx(x1) - near, fmt(len))
        else
          ls[#ls + 1] = { tx(x1), ty(y1), tx(x2), ty(y2), fmt(len) }
        end
      end
      if dim_each then
        local tol = in_mm and 0.05 or 0.002
        local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4   -- Eingabe immer in mm
        for _, p in ipairs(paths) do
          local pw, ph = p.maxx - p.minx, p.maxy - p.miny
          local is_total = math.abs(p.minx - vminx) < tol and math.abs(p.maxx - vmaxx) < tol and
                           math.abs(p.miny - vminy) < tol and math.abs(p.maxy - vmaxy) < tol
          local big_enough = math.max(pw, ph) >= min_dim
          local s1 = (not p.closed) and #p.segs == 1 and type(p.segs[1]) == "table" and p.segs[1] or nil
          if s1 and not p.in_group then
            -- einzelne gerade Linie: Laenge bemassen (waagrecht/senkrecht mit Spuren, sonst schraeg)
            StraightDim(s1, min_dim, tol)
          elseif p.closed and not p.in_group and big_enough and pw > tol and ph > tol and
             not (is_total and dim_overall) then
            if IsCircle(p, tol) then
              -- Kreis: eigener Menuepunkt "Kreis Ø" (siehe unten)
            else
              local same_w = dim_overall and math.abs(p.minx - vminx) < tol and math.abs(p.maxx - vmaxx) < tol
              local same_h = dim_overall and math.abs(p.miny - vminy) < tol and math.abs(p.maxy - vmaxy) < tol
              if each_in then
                -- innen: Masslinie durchs Teil, gemessen an der breitesten (hoechsten) Stelle
                local pair = (not same_w) and (not same_h)     -- beide Masse im selben Teil
                if not same_w then
                  local y, lo, hi = InnerPos({ p }, p.miny, p.maxy, true)
                  if y then ins[#ins + 1] = { h = true, a = tx(lo), b = tx(hi), pos = ty(y), label = fmt(hi - lo), pair = pair } end
                end
                if not same_h then
                  local x, lo, hi = InnerPos({ p }, p.minx, p.maxx, false)
                  if x then ins[#ins + 1] = { h = false, a = ty(lo), b = ty(hi), pos = tx(x), label = fmt(hi - lo), pair = pair } end
                end
              else
                -- ausserhalb: Masslinie vor (unter) bzw. links neben der ganzen Zeichnung, Hilfslinien vom Teil
                local ly = each_out and ty(vminy) or ty(p.miny)
                local lx = each_out and tx(vminx) or tx(p.minx)
                -- mit Reihenbemassung: Teile in der oberen/rechten Haelfte oben/rechts bemassen (wie die Reihe)
                local split = dim_ordinate and not each_out and not row_per_part
                if not same_w then
                  if split and (p.miny + p.maxy) / 2 > midy then
                    hs_t[#hs_t + 1] = item(tx(p.minx), tx(p.maxx), ty(p.maxy), ty(p.maxy) + near, fmt(pw))
                  else
                    hs[#hs + 1] = item(tx(p.minx), tx(p.maxx), ty(p.miny), ly - near, fmt(pw))
                    if each_out then hs[#hs].brk = ty(vminy) end     -- Hilfslinie unterbrochen
                  end
                end
                if not same_h then
                  if split and (p.minx + p.maxx) / 2 > midx then
                    vs_r[#vs_r + 1] = item(ty(p.miny), ty(p.maxy), tx(p.maxx), tx(p.maxx) + near, fmt(ph))
                  else
                    vs[#vs + 1] = item(ty(p.miny), ty(p.maxy), tx(p.minx), lx - near, fmt(ph))
                    if each_out then vs[#vs].brk = tx(vminx) end
                  end
                end
              end
            end
          end
        end
      end
      -- Gruppen als Ganzes: Breite und Hoehe des Umrisses jeder Gruppe
      if dim_each and group_mode == 2 then
        local tol = in_mm and 0.05 or 0.002
        local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4
        local groups, order = {}, {}
        for _, p in ipairs(paths) do
          if p.group then
            local g = groups[p.group]
            if not g then
              g = { list = {}, minx = math.huge, miny = math.huge, maxx = -math.huge, maxy = -math.huge }
              groups[p.group] = g; order[#order + 1] = g
            end
            g.list[#g.list + 1] = p
            g.minx = math.min(g.minx, p.minx); g.miny = math.min(g.miny, p.miny)
            g.maxx = math.max(g.maxx, p.maxx); g.maxy = math.max(g.maxy, p.maxy)
          end
        end
        for _, g in ipairs(order) do
          local pw, ph = g.maxx - g.minx, g.maxy - g.miny
          local is_total = math.abs(g.minx - vminx) < tol and math.abs(g.maxx - vmaxx) < tol and
                           math.abs(g.miny - vminy) < tol and math.abs(g.maxy - vmaxy) < tol
          if math.max(pw, ph) >= min_dim and pw > tol and ph > tol and not (is_total and dim_overall) then
            local same_w = dim_overall and math.abs(g.minx - vminx) < tol and math.abs(g.maxx - vmaxx) < tol
            local same_h = dim_overall and math.abs(g.miny - vminy) < tol and math.abs(g.maxy - vmaxy) < tol
            if each_in then
              local pair = (not same_w) and (not same_h)
              if not same_w then
                local y, lo, hi = InnerPos(g.list, g.miny, g.maxy, true)
                if y then ins[#ins + 1] = { h = true, a = tx(g.minx), b = tx(g.maxx), pos = ty(y), label = fmt(pw), pair = pair } end
              end
              if not same_h then
                local x, lo, hi = InnerPos(g.list, g.minx, g.maxx, false)
                if x then ins[#ins + 1] = { h = false, a = ty(g.miny), b = ty(g.maxy), pos = tx(x), label = fmt(ph), pair = pair } end
              end
            else
              local ly = each_out and ty(vminy) or ty(g.miny)
              local lx = each_out and tx(vminx) or tx(g.minx)
              if not same_w then
                hs[#hs + 1] = item(tx(g.minx), tx(g.maxx), ty(g.miny), ly - near, fmt(pw))
                if each_out then hs[#hs].brk = ty(vminy) end
              end
              if not same_h then
                vs[#vs + 1] = item(ty(g.miny), ty(g.maxy), tx(g.minx), lx - near, fmt(ph))
                if each_out then vs[#vs].brk = tx(vminx) end
              end
            end
          end
        end
      end
      if dim_circle then                   -- Kreise: Radius mit Pfeil von aussen
        local tol = in_mm and 0.05 or 0.002
        local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4
        for _, p in ipairs(paths) do
          local pw, ph = p.maxx - p.minx, p.maxy - p.miny
          if not p.in_group and IsCircle(p, tol) then   -- Kreise unabhaengig von "Einzelmasse ab"
            cs[#cs + 1] = { tx((p.minx + p.maxx) / 2), ty((p.miny + p.maxy) / 2), pw * scale / 2, "R " .. fmt(pw / 2) }
          end
        end
      end
      if dim_poly then
        local tol = in_mm and 0.05 or 0.002
        local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4
        for _, p in ipairs(paths) do
          local pw, ph = p.maxx - p.minx, p.maxy - p.miny
          if not p.closed and not p.in_group and #p.segs > 1 and math.max(pw, ph) >= min_dim then
            for _, s in ipairs(p.segs) do
              if type(s) == "table" then StraightDim(s, tol, tol) end
            end
          end
        end
      end
      -- naechstgelegene zuerst; wer kollidiert, rutscht eine Spur weiter nach aussen
      local function place(list, total, fixed, dir)
        dir = dir or -1                    -- -1: nach unten/links weiterruecken, 1: nach oben/rechts
        table.sort(list, function(p, q) return p.ref > q.ref end)
        if total then list[#list + 1] = total end
        local done = {}
        for _, q in ipairs(fixed or {}) do done[#done + 1] = q end   -- Vectric-Masse bleiben, wo sie sind
        for _, it in ipairs(list) do
          local moved = true
          while moved do
            moved = false
            for _, q in ipairs(done) do
              if it.lo < q.hi and it.hi > q.lo and math.abs(it.line - q.line) < lane - 0.01 then
                it.line = q.line + dir * lane
                moved = true
              end
            end
          end
          done[#done + 1] = it
        end
      end
      local th, tv
      -- Gesamtmass innen nur, wenn die Zeichnung aus einem Teil besteht (ein geschlossener
      -- Vektor bildet den ganzen Umriss) - sonst liefe die Linie quer durch mehrere Teile
      local one_part = false
      if dim_overall and overall_in then
        local tol1 = in_mm and 0.05 or 0.002
        for _, p in ipairs(paths) do
          if p.closed and math.abs(p.minx - vminx) < tol1 and math.abs(p.maxx - vmaxx) < tol1 and
             math.abs(p.miny - vminy) < tol1 and math.abs(p.maxy - vmaxy) < tol1 then one_part = true end
        end
      end
      if dim_overall and overall_in and one_part then
        -- innen: ueber die ganze Breite/Hoehe, auf der Hoehe, wo die Zeichnung am breitesten ist
        local all = {}
        for _, p in ipairs(paths) do all[#all + 1] = p end
        local y = InnerPos(all, vminy, vmaxy, true)
        local x = InnerPos(all, vminx, vmaxx, false)
        if y then ins[#ins + 1] = { h = true, a = tx(vminx), b = tx(vmaxx), pos = ty(y), label = fmt(vmaxx - vminx), pair = x ~= nil } end
        if x then ins[#ins + 1] = { h = false, a = ty(vminy), b = ty(vmaxy), pos = tx(x), label = fmt(vmaxy - vminy), pair = y ~= nil } end
      elseif dim_overall then
        th = item(tx(vminx), tx(vmaxx), ty(vminy), ty(vminy) - far, fmt(vmaxx - vminx))
        tv = item(ty(vminy), ty(vmaxy), tx(vminx), tx(vminx) - far, fmt(vmaxy - vminy))
      end
      -- doppelte Masse (gleicher Wert, praktisch gleiche Strecke) nur 1x zeigen, auch gegen Gesamtmass
      local function same(p, q)
        local t = math.max(1.5 * MM, 0.02 * math.abs(q.b - q.a))
        return p.label == q.label and math.abs(p.a - q.a) < t and math.abs(p.b - q.b) < t
      end
      local function dedupe(list, total, fixed)
        table.sort(list, function(p, q) return p.ref > q.ref end)   -- naechstgelegenes bleibt
        local out = {}
        for _, it in ipairs(list) do
          local dup = total and same(it, total)
          for _, q in ipairs(fixed) do if not dup and same(it, q) then dup = true end end   -- schon als Vectric-Mass da
          for _, q in ipairs(out) do if not dup and same(it, q) then dup = true end end
          if not dup then out[#out + 1] = it end
        end
        return out
      end
      -- Gesamtmass, das es schon als Vectric-Bemassung gibt, nicht doppelt zeichnen
      if th then for _, q in ipairs(vfix_h) do if same(th, q) then th = nil; break end end end
      if tv then for _, q in ipairs(vfix_v) do if same(tv, q) then tv = nil; break end end end
      hs = dedupe(hs, th, vfix_h); vs = dedupe(vs, tv, vfix_v)
      hs_t = dedupe(hs_t, nil, {}); vs_r = dedupe(vs_r, nil, {})
      -- Innenmasse ebenfalls nicht doppelt
      do
        local keep = {}
        for _, it in ipairs(ins) do
          local dup = false
          for _, q in ipairs(it.h and vfix_h or vfix_v) do if same(it, q) then dup = true end end
          -- nur doppelt, wenn auch an derselben Stelle (gleiche Teile nebeneinander behalten je ihr Mass)
          for _, q in ipairs(keep) do
            if q.h == it.h and same(it, q) and math.abs(q.pos - it.pos) < math.max(1.5 * MM, 0.02 * math.abs(q.b - q.a)) then dup = true end
          end
          if not dup then keep[#keep + 1] = it end
        end
        ins = keep
      end
      place(hs, th, vfix_h); place(vs, tv, vfix_v)
      place(hs_t, nil, {}, 1); place(vs_r, nil, {}, 1)

      -- Schraege Masse: Abstand so weit vergroessern, bis die Masslinie samt Zahl frei liegt
      local boxes = {}
      for _, it in ipairs(hs) do boxes[#boxes + 1] = { it.lo, it.line - 0.5 * fs, it.hi, it.line + 1.3 * fs } end
      for _, it in ipairs(vs) do boxes[#boxes + 1] = { it.line - 1.3 * fs, it.lo, it.line + 0.5 * fs, it.hi } end
      for _, it in ipairs(vfix_h) do boxes[#boxes + 1] = { it.lo, it.line - 0.8 * fs, it.hi, it.line + 1.3 * fs } end
      for _, it in ipairs(vfix_v) do boxes[#boxes + 1] = { it.line - 1.3 * fs, it.lo, it.line + 0.8 * fs, it.hi } end
      for _, it in ipairs(ins) do
        if it.h then boxes[#boxes + 1] = { it.a, it.pos - 0.6 * fs, it.b, it.pos + 0.9 * fs }
        else boxes[#boxes + 1] = { it.pos - 0.9 * fs, it.a, it.pos + 0.6 * fs, it.b } end
      end
      local function hit(x, y, r)
        for _, b in ipairs(boxes) do
          if x + r > b[1] and x - r < b[3] and y + r > b[2] and y - r < b[4] then return true end
        end
        return false
      end
      for _, l in ipairs(ls) do
        local x1, y1, x2, y2 = l[1], l[2], l[3], l[4]
        local len = math.sqrt((x2 - x1) ^ 2 + (y2 - y1) ^ 2)
        local nx, ny = -(y2 - y1) / len, (x2 - x1) / len
        if ny > 1e-9 or (math.abs(ny) <= 1e-9 and nx > 0) then nx, ny = -nx, -ny end   -- wie offsetDim
        local off = near
        for _ = 1, 8 do
          local busy = false
          for i = 0, 12 do
            local t = i / 12
            local px = x1 + (x2 - x1) * t + nx * off
            local py = y1 + (y2 - y1) * t + ny * off
            if hit(px, py, 0.5 * fs) then busy = true; break end
          end
          if not busy then break end
          off = off + lane
        end
        l.off = off
        -- belegte Flaeche merken, damit weitere schraege Masse ausweichen
        local ax, ay, bx, by = x1 + nx * off, y1 + ny * off, x2 + nx * off, y2 + ny * off
        l.ex, l.ey = math.min(ax, bx) - fs, math.min(ay, by) - fs     -- aeusserste Ecke samt Zahl
        boxes[#boxes + 1] = { math.min(ax, bx) - 0.5 * fs, math.min(ay, by) - 0.5 * fs,
                              math.max(ax, bx) + 0.5 * fs, math.max(ay, by) + 0.5 * fs }
      end
      -- Reihenbemassung (Lochmitten/Linien), gemessen ab der linken unteren Ecke. Aufgeteilt nach Lage:
      -- X-Werte von Punkten in der unteren Haelfte unten, aus der oberen Haelfte oben; Y-Werte links/rechts.
      -- Die Reihe bekommt die erste Spur direkt an der Zeichnung; Autobemassungen ruecken nach aussen.
      local ords, band_b, band_l, band_t, band_r = nil, nil, nil, nil, nil
      if dim_ordinate then
        local tol = in_mm and 0.05 or 0.002
        -- Diagnose (einmal je Seite): was die Reihenbemassung von jedem Vektor haelt
        if not row_diag_done then
          row_diag_done = true
          diag_lines[#diag_lines + 1] = string.format("--- Reihenbemassung: Mitte x %.2f y %.2f, Bezug %d, Art %d ---", (vminx + vmaxx) / 2, (vminy + vmaxy) / 2, row_ref, row_mode)
          for i, p in ipairs(paths) do
            if i > 80 then diag_lines[#diag_lines + 1] = "  ..." break end
            local nl, nc = 0, 0
            for _, c in ipairs(p.cmds) do if c[1] == "l" then nl = nl + 1 elseif c[1] == "c" then nc = nc + 1 end end
            diag_lines[#diag_lines + 1] = string.format("  #%d %s box %.2f %.2f %.2f %.2f | l=%d c=%d arcs=%d | Kreis=%s Langloch=%s",
              i, p.closed and "zu" or "offen", p.minx, p.miny, p.maxx, p.maxy, nl, nc, #p.arcs,
              tostring(IsCircle(p, tol)), tostring(IsSlot(p, tol)))
          end
        end
        local base = 4 * MM                            -- erste Spur, direkt an der Zeichnung bzw. am Teil
        -- Reihe fuer einen Bereich (ganze Zeichnung oder ein Teil) mit Umriss X0..X1, Y0..Y1 aus den Vektoren plist
        local function Rows(plist, X0, Y0, X1, Y1)
          local gmx, gmy = (X0 + X1) / 2, (Y0 + Y1) / 2
          local L = { b = {}, t = {}, l = {}, r = {} }   -- je Wert: Kante des Punkts zur Seite hin
          -- strong: Langloch/Linie (gehoert eindeutig auf seine Seite); runde Bohrungen sind "schwach"
          local function addv(list, v, edge, sgn, strong)
            for _, q in ipairs(list) do
              if math.abs(q.v - v) < tol then
                if sgn * edge > sgn * q.e then q.e = edge end   -- der Seite naechster Punkt
                q.strong = q.strong or strong
                return
              end
            end
            list[#list + 1] = { v = v, e = edge, strong = strong }
          end
          local function addp(cx, cy, x0, y0, x1, y1, fixed, strong)
            if cy > gmy and not fixed then addv(L.t, cx, y1, 1, strong) else addv(L.b, cx, y0, -1, strong) end
            if cx > gmx and not fixed then addv(L.r, cy, x1, 1, strong) else addv(L.l, cy, x0, -1, strong) end
          end
          for _, p in ipairs(plist) do
            if row_ref ~= 2 and (IsCircle(p, tol) or IsSlot(p, tol)) then   -- Mitten von Loechern und Langloechern
              -- Schalter "Bohrungen nur unten/links": runde Bohrungen nicht nach Seiten aufteilen
              local round = IsCircle(p, tol)
              local fixed = row_holes_once and round
              addp((p.minx + p.maxx) / 2, (p.miny + p.maxy) / 2, p.minx, p.miny, p.maxx, p.maxy, fixed, not round)
            end
            if row_ref ~= 1 and not p.closed then        -- Lage gerader Linien (offene Vektoren)
              for _, sg in ipairs(p.segs) do
                if type(sg) == "table" then
                  local dx, dy = math.abs(sg[3] - sg[1]), math.abs(sg[4] - sg[2])
                  local y0, y1 = math.min(sg[2], sg[4]), math.max(sg[2], sg[4])
                  local x0, x1 = math.min(sg[1], sg[3]), math.max(sg[1], sg[3])
                  if dx < tol and dy > tol then          -- senkrecht -> X-Wert
                    if (y0 + y1) / 2 > gmy then addv(L.t, x0, y1, 1, true) else addv(L.b, x0, y0, -1, true) end
                  elseif dy < tol and dx > tol then      -- waagrecht -> Y-Wert
                    if (x0 + x1) / 2 > gmx then addv(L.r, y0, x1, 1, true) else addv(L.l, y0, x0, -1, true) end
                  end
                end
              end
            end
          end
          -- Reihe oben bzw. rechts nur weglassen, wenn sie genau dieselben Werte haette wie unten bzw. links
          local function strip(list, other)
            if #list ~= #other then return list end
            for _, q in ipairs(list) do
              local dup = false
              for _, o in ipairs(other) do if math.abs(o.v - q.v) < tol then dup = true; break end end
              if not dup then return list end
            end
            return {}
          end
          L.t = strip(L.t, L.b); L.r = strip(L.r, L.l)
          -- Wert in beiden Reihen nur einmal: beim Langloch/der Linie; nur Bohrungen -> unten bzw. links
          local function dedup(near, far)
            local keep_n, keep_f = {}, {}
            for _, q in ipairs(near) do keep_n[q] = true end
            for _, q in ipairs(far) do keep_f[q] = true end
            for _, a in ipairs(near) do
              for _, b in ipairs(far) do
                if math.abs(a.v - b.v) < tol then
                  if b.strong and not a.strong then keep_n[a] = false
                  elseif not b.strong then keep_f[b] = false end
                end
              end
            end
            local n2, f2 = {}, {}
            for _, q in ipairs(near) do if keep_n[q] then n2[#n2 + 1] = q end end
            for _, q in ipairs(far) do if keep_f[q] then f2[#f2 + 1] = q end end
            return n2, f2
          end
          L.b, L.t = dedup(L.b, L.t); L.l, L.r = dedup(L.l, L.r)
          local function band(list, origin)
            if #list == 0 then return nil end
            table.sort(list, function(a, b) return a.v < b.v end)
            if row_mode == 3 then return base + 2 * fs + 1 * MM end   -- Kette: Zahlen auf der Masslinie
            local maxw = 0
            for _, q in ipairs(list) do maxw = math.max(maxw, TextWidth(fmt(q.v - origin), fs)) end
            return base + 2.5 * MM + maxw + 1 * MM       -- steigend: Zahlen quer am Ende
          end
          local g = { b = L.b, t = L.t, l = L.l, r = L.r, x0 = X0, y0 = Y0, x1 = X1, y1 = Y1,
                      eb = ty(Y0) - base, et = ty(Y1) + base, el = tx(X0) - base, er = tx(X1) + base }
          g.bb, g.bt = band(L.b, X0), band(L.t, X0)
          g.bl, g.br = band(L.l, Y0), band(L.r, Y0)
          if g.bb or g.bt or g.bl or g.br then return g end
          return nil
        end
        local groups = {}
        if row_per_part then
          -- je Teil: geschlossene Vektoren, die in keinem anderen liegen, sind Teile; alles in ihrem Umriss gehoert dazu
          local parts = {}
          for _, p in ipairs(paths) do
            if p.closed then
              local inside = false
              for _, q in ipairs(paths) do
                if q ~= p and q.closed and q.minx <= p.minx + tol and q.maxx >= p.maxx - tol and
                   q.miny <= p.miny + tol and q.maxy >= p.maxy - tol and
                   (q.maxx - q.minx) * (q.maxy - q.miny) > (p.maxx - p.minx) * (p.maxy - p.miny) + tol then
                  inside = true; break
                end
              end
              if not inside then parts[#parts + 1] = p end
            end
          end
          for _, part in ipairs(parts) do
            local plist = {}
            for _, p in ipairs(paths) do
              if p ~= part and p.minx >= part.minx - tol and p.maxx <= part.maxx + tol and
                 p.miny >= part.miny - tol and p.maxy <= part.maxy + tol then plist[#plist + 1] = p end
            end
            local g = Rows(plist, part.minx, part.miny, part.maxx, part.maxy)
            if g then groups[#groups + 1] = g end
          end
        else
          local g = Rows(paths, vminx, vminy, vmaxx, vmaxy)
          if g then groups[1] = g end
        end
        if #groups > 0 then
          ords = { groups = groups }
          if not row_per_part then
            local g = groups[1]
            band_b, band_t, band_l, band_r = g.bb, g.bt, g.bl, g.br
            -- Autobemassungen ausserhalb der Zeichnung um die Breite der Reihe nach aussen schieben
            if band_b then for _, it in ipairs(hs) do if it.line < ty(vminy) - 0.01 then it.line = it.line - band_b end end end
            if band_l then for _, it in ipairs(vs) do if it.line < tx(vminx) - 0.01 then it.line = it.line - band_l end end end
            if band_t then for _, it in ipairs(hs_t) do it.line = it.line + band_t end end
            if band_r then for _, it in ipairs(vs_r) do it.line = it.line + band_r end end
          else
            -- je Teil: Masse dieses Teils (unten/links am Teil) um die Breite seiner Reihe nach aussen schieben
            for _, g in ipairs(groups) do
              local ex0, ex1, ey0, ey1 = tx(g.x0) - 0.5, tx(g.x1) + 0.5, ty(g.y0) - 0.5, ty(g.y1) + 0.5
              if g.bb then
                for _, it in ipairs(hs) do
                  if math.abs(it.ref - ty(g.y0)) < 0.5 and it.a >= ex0 and it.b <= ex1 and it.line < it.ref then it.line = it.line - g.bb end
                end
              end
              if g.bl then
                for _, it in ipairs(vs) do
                  if math.abs(it.ref - tx(g.x0)) < 0.5 and it.a >= ey0 and it.b <= ey1 and it.line < it.ref then it.line = it.line - g.bl end
                end
              end
            end
            -- je Teil: Platz am Rand der Zeichnung nur fuer Teile, die dort liegen
            for _, g in ipairs(groups) do
              if math.abs(g.y0 - vminy) < tol and g.bb then band_b = math.max(band_b or 0, g.bb) end
              if math.abs(g.x0 - vminx) < tol and g.bl then band_l = math.max(band_l or 0, g.bl) end
              if math.abs(g.y1 - vmaxy) < tol and g.bt then band_t = math.max(band_t or 0, g.bt) end
              if math.abs(g.x1 - vmaxx) < tol and g.br then band_r = math.max(band_r or 0, g.br) end
            end
          end
        end
      end
      -- benoetigter Platz unter bzw. links neben der Zeichnung
      local depth = 0
      for _, it in ipairs(hs) do depth = math.max(depth, ty(vminy) - it.line) end
      for _, it in ipairs(vs) do depth = math.max(depth, tx(vminx) - it.line) end
      for _, l in ipairs(ls) do                      -- weit versetzte schraege Masse brauchen Platz
        if l.ex then depth = math.max(depth, tx(vminx) - l.ex, ty(vminy) - l.ey) end
      end
      depth = math.max(depth, band_b or 0, band_l or 0)
      -- Platz oben/rechts (teilt sich die Reserve mit den Radius-Beschriftungen)
      local tr = math.max(band_t or 0, band_r or 0)
      for _, it in ipairs(hs_t) do tr = math.max(tr, it.line - ty(vmaxy) + 1.3 * fs) end
      for _, it in ipairs(vs_r) do tr = math.max(tr, it.line - tx(vmaxx) + 1.3 * fs) end
      if rres_base == nil then rres_base = rres end
      local want = math.max(rres_base, tr)
      local grew = want > rres + 0.5
      rres = math.max(rres, want)
      for _, it in ipairs(hs_t) do hs[#hs + 1] = it end
      for _, it in ipairs(vs_r) do vs[#vs + 1] = it end
      return hs, vs, cs, depth, ls, ins, ords, grew
    end

    Layout(dim_res)
    local hdims, vdims, cdims, depth, ldims, idims, odims, grew = PlanDims()
    if depth > dim_res + 0.5 or grew then  -- mehr Spuren noetig (unten/links oder oben/rechts) -> neu aufteilen
      Layout(math.max(depth, dim_res))
      hdims, vdims, cdims, _, ldims, idims, odims = PlanDims()
    end
    if scale_mode == 3 and too_big ~= nil then
      local nm = string.format("%g", too_big):gsub("%.", lang == 2 and "." or ",")
      DisplayMessageBox(T("Die Zeichnung passt im Massstab " .. scale_txt .. " nicht auf " .. pname .. ".\n\n" ..
                          "Kleinster passender Normmassstab: 1:" .. nm ..
                          "\n(oder \"Einpassen\" waehlen)",
                          "The drawing does not fit on " .. pname .. " at scale " .. scale_txt .. ".\n\n" ..
                          "Smallest standard scale that fits: 1:" .. nm ..
                          "\n(or choose \"Fit to page\")"))
      return false
    end

    -- 1) Zeichnung
    local s = { f(line_mm * MM) .. " w 1 J 1 j " .. ColorOps(vec_color) }
    local last_col = nil
    local last_w, last_dash = f(line_mm * MM), "[] 0 d"
    for _, p in ipairs(paths) do
      -- Linienart / Staerke des Layers (ohne Eintrag: durchgezogen, Linienstaerke von oben)
      local st = p.color and p.color.lname and layer_styles[p.color.lname] or nil
      if st then used_styles[p.color.lname] = true end
      local lw = ((st and st.mm) or line_mm) * MM
      local dash = "[] 0 d"
      if st and st.kind > 1 then
        -- Luecke waechst mit der Staerke (runde Linienenden ragen je eine halbe Staerke hinein)
        local g = math.max(1.2 * MM, 2.5 * lw)
        if st.kind == 2 then dash = "[" .. f(2.5 * g) .. " " .. f(g) .. "] 0 d"
        elseif st.kind == 3 then dash = "[" .. f(5 * g) .. " " .. f(g) .. " 0 " .. f(g) .. "] 0 d"
        elseif st.kind == 4 then dash = "[0 " .. f(math.max(0.8 * MM, 2.5 * lw)) .. "] 0 d"
        else dash = "[" .. f(5 * g) .. " " .. f(g) .. " 0 " .. f(g) .. " 0 " .. f(g) .. "] 0 d" end
      end
      if f(lw) ~= last_w then last_w = f(lw); s[#s + 1] = last_w .. " w" end
      if dash ~= last_dash then last_dash = dash; s[#s + 1] = dash end
      if vec_color == 6 then                 -- Farbe des Layers uebernehmen
        local rgb = p.color or { 0, 0, 0 }
        if rgb[1] > 0.9 and rgb[2] > 0.9 and rgb[3] > 0.9 then rgb = { 0.6, 0.6, 0.6 } end  -- weiss -> grau
        local col = string.format("%.3f %.3f %.3f", rgb[1], rgb[2], rgb[3])
        if col ~= last_col then
          s[#s + 1] = col .. " RG"
          last_col = col
        end
      end
      for _, cmd in ipairs(p.cmds) do
        local k = cmd[1]
        if k == "m" or k == "l" then
          s[#s + 1] = f(tx(cmd[2])) .. " " .. f(ty(cmd[3])) .. " " .. k
        elseif k == "c" then
          s[#s + 1] = f(tx(cmd[2])) .. " " .. f(ty(cmd[3])) .. " " ..
                      f(tx(cmd[4])) .. " " .. f(ty(cmd[5])) .. " " ..
                      f(tx(cmd[6])) .. " " .. f(ty(cmd[7])) .. " c"
        else
          s[#s + 1] = "h"
        end
      end
      s[#s + 1] = "S"
    end
    if last_dash ~= "[] 0 d" then s[#s + 1] = "[] 0 d" end
    if border then
      s[#s + 1] = "q 0.3 w 0.6 G " .. f(tx(border[1])) .. " " .. f(ty(border[2])) .. " " ..
        f((border[3] - border[1]) * scale) .. " " .. f((border[4] - border[2]) * scale) .. " re S Q"
    end

    -- 2) Bemassung
    if not dim_line_mm or dim_line_mm <= 0 then dim_line_mm = 0.25 end
    local d = Draw.new(fs, dim_line_mm * MM)
    if arrow_mm and arrow_mm > 0 then d.arrow = arrow_mm * MM end
    d.arrow = d.arrow * dim_k                 -- Pfeile wachsen/schrumpfen mit der Bemassung
    d.inline = text_inline
    d:add("q " .. f(dim_line_mm * MM) .. " w " .. ColorOps(dim_color))
    for _, it in ipairs(hdims) do d:hdim(it.a, it.b, it.ref, it.line, it.label, nil, it.brk) end
    for _, it in ipairs(vdims) do d:vdim(it.a, it.b, it.ref, it.line, it.label, nil, it.brk) end
    -- Kreise: Radius mit Pfeil von aussen (schraeg rechts oben, weicht bei Bedarf entlang des Kreises aus)
    for _, c in ipairs(cdims) do
      local a0 = math.pi / 4
      if radius_in then
        d:radiusInside(c[1], c[2], c[1] + c[3] * math.cos(a0), c[2] + c[3] * math.sin(a0), c[4])
      else
        d:radius(c[1], c[2], c[1] + c[3] * math.cos(a0), c[2] + c[3] * math.sin(a0), c[4], a0 - math.pi, 2 * math.pi)
      end
    end
    for _, l in ipairs(ldims) do d:offsetDim(l[1], l[2], l[3], l[4], l[5], l.off or near) end
    -- Innenmasse (Masslinie durchs Teil, ohne Masshilfslinien)
    -- erst die waagrechten; ihre Linien sind dann Hindernis fuer die senkrechten Zahlen
    for _, it in ipairs(idims) do
      if it.h then
        d:hdim(it.a, it.b, it.pos, it.pos, it.label, it.pair and "pair" or true)
        d.boxes[#d.boxes + 1] = { it.a, it.pos - 0.3 * MM, it.b, it.pos + 0.3 * MM }
      end
    end
    for _, it in ipairs(idims) do
      if not it.h then d:vdim(it.a, it.b, it.pos, it.pos, it.label, it.pair and "pair" or true) end
    end

    -- Steigende Bemassung der Lochmitten (Ordinaten): Hilfslinie vom Loch bis zur Bezugslinie,
    -- Zahl am Ende; zu dicht liegende Zahlen werden seitlich versetzt (kurzer Knick)
    if odims then
      local gap, step = 1 * MM, 1.15 * fs
      -- side: "b" unten, "t" oben, "l" links, "r" rechts
      local function run(list, side, g)
        if #list == 0 then return end
        local horiz = (side == "b" or side == "t")
        local sgn = (side == "t" or side == "r") and 1 or -1     -- Richtung von der Zeichnung weg
        local origin = horiz and g.x0 or g.y0
        local function P(v) return horiz and tx(v) or ty(v) end
        local function Q(e) return horiz and ty(e) or tx(e) end  -- Lage quer zur Reihe (Seitenkoordinate)
        local items = { { pos = P(origin), v = origin, lab = fmt(0), from = nil } }
        for _, q in ipairs(list) do
          items[#items + 1] = { pos = P(q.v), v = q.v, lab = fmt(q.v - origin), from = Q(q.e) + sgn * gap }
        end
        if #items > 1 and math.abs(items[2].pos - items[1].pos) < 0.01 then table.remove(items, 1) end
        -- Ende (rechte bzw. obere Kante der Zeichnung) mitnehmen, damit die Kette geschlossen ist
        local vend = horiz and g.x1 or g.y1
        if math.abs(items[#items].pos - P(vend)) > 0.01 then
          items[#items + 1] = { pos = P(vend), v = vend, lab = fmt(vend - origin), from = nil }
        end
        local edge = g["e" .. side]
        -- Hilfslinie vom Punkt bis 'to', unterbrochen: kurzes Stueck am Loch/an der Linie, dann erst ab dem Umriss
        local rimv = (side == "b") and g.y0 or (side == "t") and g.y1 or (side == "l") and g.x0 or g.x1
        local rim = Q(rimv) + sgn * gap
        local function seg(a, b, pos)
          if horiz then d:line(pos, a, pos, b) else d:line(a, pos, b, pos) end
        end
        local function ext(it, to)
          local from = it.from or rim
          if it.from and sgn * (rim - from) > 5 * MM then
            seg(from, from + sgn * 3 * MM, it.pos); seg(rim, to, it.pos)
          else
            seg(from, to, it.pos)
          end
        end
        if row_mode == 3 then
          -- Kettenmass: Hilfslinien bis zur Masslinie, dann Mass von Punkt zu Punkt
          for _, it in ipairs(items) do ext(it, edge + sgn * 1 * MM) end
          for i = 1, #items - 1 do
            local a, b = items[i], items[i + 1]
            local lab = fmt(b.v - a.v)
            if horiz then d:hdim(a.pos, b.pos, edge, edge, lab, true) else d:vdim(a.pos, b.pos, edge, edge, lab, true) end
          end
          return
        end
        local last = -math.huge
        for _, it in ipairs(items) do
          it.t = math.max(it.pos, last + step); last = it.t
        end
        for _, it in ipairs(items) do
          ext(it, edge)
          if horiz then
            d:line(it.pos, edge, it.t, edge + sgn * 1.5 * MM)
            d:text(it.t + 0.35 * fs, edge + sgn * 2 * MM, it.lab, fs, true, (sgn < 0) and "right" or "left")
          else
            d:line(edge, it.pos, edge + sgn * 1.5 * MM, it.t)
            d:text(edge + sgn * 2 * MM, it.t - 0.35 * fs, it.lab, fs, false, (sgn < 0) and "right" or "left")
          end
        end
      end
      for _, g in ipairs(odims.groups) do
        run(g.b, "b", g); run(g.t, "t", g)
        run(g.l, "l", g); run(g.r, "r", g)
      end
    end

    -- Radien an Boegen: alle Boegen; mit "gleiche Radien nur einmal" je Vektor jeder Radius nur 1x
    if dim_radius then
      local tol = in_mm and 0.05 or 0.002
      local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4
      local all_done = {}                  -- gleicher Bogen (Mittelpunkt + Radius) nur einmal
      for _, p in ipairs(paths) do
        local pw, ph = p.maxx - p.minx, p.maxy - p.miny
        local is_circle = IsCircle(p, tol)
        if not p.in_group and math.max(pw, ph) >= min_dim and not (is_circle and dim_circle) then
          local done = {}
          for _, a in ipairs(p.arcs) do
            local seen = false
            if radius_once then
              for _, r in ipairs(done) do if math.abs(r - a.r) < tol then seen = true end end
            end
            for _, q in ipairs(all_done) do
              if math.abs(q.r - a.r) < tol and math.abs(q.cx - a.cx) < tol and math.abs(q.cy - a.cy) < tol then seen = true end
            end
            if not seen and a.r > tol then
              done[#done + 1] = a.r
              all_done[#all_done + 1] = a
              if radius_in then
                d:radiusInside(tx(a.cx), ty(a.cy), tx(a.px), ty(a.py), "R " .. fmt(a.r))
              else
                d:radius(tx(a.cx), ty(a.cy), tx(a.px), ty(a.py), "R " .. fmt(a.r), a.sa, a.sw)
              end
            end
          end
        end
      end
    end

    -- Winkel an Ecken zwischen zwei Geraden (90 und 180 Grad werden ausgelassen)
    if dim_angle then
      local min_dim = in_mm and min_dim_mm or min_dim_mm / 25.4
      -- gleicher Winkel in der Naehe (z. B. Innen- und Aussenkontur einer Doppellinie)
      -- wird nur einmal bemasst
      local placed = {}
      local near_pt = 8 * MM
      local function already(x, y, deg)
        for _, q in ipairs(placed) do
          if math.abs(q[3] - deg) < 0.5 and (q[1] - x) ^ 2 + (q[2] - y) ^ 2 < near_pt * near_pt then
            return true
          end
        end
        placed[#placed + 1] = { x, y, deg }
        return false
      end
      for _, p in ipairs(paths) do
        local pw, ph = p.maxx - p.minx, p.maxy - p.miny
        if not p.in_group and math.max(pw, ph) >= min_dim then
          local shown = {}                 -- geschlossener Vektor: gleicher Winkel nur einmal
          for _, cn in ipairs(PathCorners(p)) do
            local deg = cn[7]
            local key = fmtAng(deg)
            if math.abs(deg - 90) > 0.5 and deg > 0.5 and deg < 179.5 and
               not (p.closed and shown[key]) and
               not already(tx(cn[1]), ty(cn[2]), deg) then
              shown[key] = true
              d:angleDim(tx(cn[1]), ty(cn[2]), tx(cn[3]), ty(cn[4]), tx(cn[5]), ty(cn[6]), key)
            end
          end
        end
      end
    end

    -- Manuelle Masse aus den Hilfslinien des Bemassungs-Layers
    -- Fuer die Masshilfslinien: alle Vektoren als gerade Stuecke (Modellkoordinaten)
    local segs = nil
    local function Segments()
      if segs then return segs end
      segs = {}
      for _, p in ipairs(paths) do
        local sx, sy, lx, ly = nil, nil, nil, nil
        for _, cmd in ipairs(p.cmds) do
          local k = cmd[1]
          if k == "m" then
            sx, sy, lx, ly = cmd[2], cmd[3], cmd[2], cmd[3]
          elseif k == "l" then
            segs[#segs + 1] = { lx, ly, cmd[2], cmd[3] }
            lx, ly = cmd[2], cmd[3]
          elseif k == "c" then                       -- Bezier abtasten
            local px, py = lx, ly
            for i = 1, 16 do
              local t = i / 16
              local a, b, c, e = (1 - t) ^ 3, 3 * (1 - t) ^ 2 * t, 3 * (1 - t) * t * t, t ^ 3
              local qx = a * lx + b * cmd[2] + c * cmd[4] + e * cmd[6]
              local qy = a * ly + b * cmd[3] + c * cmd[5] + e * cmd[7]
              segs[#segs + 1] = { px, py, qx, qy }
              px, py = qx, qy
            end
            lx, ly = cmd[6], cmd[7]
          elseif k == "h" and sx then
            segs[#segs + 1] = { lx, ly, sx, sy }
            lx, ly = sx, sy
          end
        end
      end
      return segs
    end
    -- naechster Treffer eines Strahls P + t*(nx,ny), t > 0, mit einem Vektor
    local max_reach = 0.3 * math.sqrt((vmaxx - vminx) ^ 2 + (vmaxy - vminy) ^ 2)
    local touch = in_mm and 0.5 or 0.02                 -- Strahl "streift" einen Punkt (Tangente, Ecke)
    local function RayHit(px, py, nx, ny)
      local best = nil
      for _, sg in ipairs(Segments()) do
        local dx, dy = sg[3] - sg[1], sg[4] - sg[2]
        local den = nx * dy - ny * dx
        if math.abs(den) > 1e-12 then
          local ax, ay = sg[1] - px, sg[2] - py
          local t = (ax * dy - ay * dx) / den
          local u = (ax * ny - ay * nx) / den
          if u >= -1e-9 and u <= 1 + 1e-9 and t > 1e-6 and t <= max_reach and (best == nil or t < best) then
            best = t
          end
        end
        -- Endpunkte, an denen der Strahl knapp vorbeigeht (z. B. Kreis-Tangente)
        for _, q in ipairs({ { sg[1], sg[2] }, { sg[3], sg[4] } }) do
          local qx, qy = q[1] - px, q[2] - py
          local t = qx * nx + qy * ny
          if t > 1e-6 and t <= max_reach and math.abs(qx * ny - qy * nx) <= touch and (best == nil or t < best) then
            best = t
          end
        end
      end
      return best
    end
    -- Masshilfslinie vom Vektor bis knapp ueber die Masslinie (senkrecht zur Masslinie)
    -- liegt der Punkt schon auf einem Vektor? Dann braucht er keine Hilfslinie
    local function OnVector(px, py)
      for _, sg in ipairs(Segments()) do
        local dx, dy = sg[3] - sg[1], sg[4] - sg[2]
        local l2 = dx * dx + dy * dy
        local t = 0
        if l2 > 0 then t = math.max(0, math.min(1, ((px - sg[1]) * dx + (py - sg[2]) * dy) / l2)) end
        local qx, qy = sg[1] + t * dx - px, sg[2] + t * dy - py
        if qx * qx + qy * qy <= touch * touch then return true end
      end
      return false
    end
    local function ExtLine(px, py, nx, ny)
      if OnVector(px, py) then return end
      local t1, t2 = RayHit(px, py, nx, ny), RayHit(px, py, -nx, -ny)
      local t, sx = t1, 1
      if t2 and (t == nil or t2 < t) then t, sx = t2, -1 end
      if not t then return end
      local hx, hy = px + sx * nx * t, py + sx * ny * t        -- Treffpunkt am Vektor
      local ax, ay = tx(px), ty(py)
      local bx, by = tx(hx), ty(hy)
      local len = math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
      local gap, over = EXT_GAP, 1.5 * MM
      if len <= gap + 0.1 then return end
      local ux, uy = (ax - bx) / len, (ay - by) / len        -- vom Vektor zur Masslinie
      d:line(bx + ux * gap, by + uy * gap, ax + ux * over, ay + uy * over)
    end
    -- Hilfslinie vom bekannten Messpunkt (px, py) zum Masslinien-Ende (ex, ey)
    local function ExtTo(px, py, ex, ey)
      local ax, ay = tx(ex), ty(ey)
      local bx, by = tx(px), ty(py)
      local len = math.sqrt((bx - ax) ^ 2 + (by - ay) ^ 2)
      local gap, over = EXT_GAP, 1.5 * MM
      if len <= gap + 0.1 then return end
      local ux, uy = (ax - bx) / len, (ay - by) / len
      -- Laeuft die Hilfslinie tangential vom Bauteil weg (z. B. Kreis-Scheitel), klebt sie anfangs
      -- an der Kontur -> erst dort beginnen, wo sie sich sichtbar von der Kontur geloest hat
      local clear = (line_mm * MM) / 2 + 0.5 * MM
      local start, sstep = 0, 0.25 * MM
      local seg = Segments()
      while start < len - gap do
        local mx, my = px + ux * start / scale, py + uy * start / scale
        local dmin = math.huge
        for _, sg in ipairs(seg) do
          local dx, dy = sg[3] - sg[1], sg[4] - sg[2]
          local l2 = dx * dx + dy * dy
          local t = 0
          if l2 > 0 then t = math.max(0, math.min(1, ((mx - sg[1]) * dx + (my - sg[2]) * dy) / l2)) end
          local qx, qy = sg[1] + t * dx - mx, sg[2] + t * dy - my
          local dd = qx * qx + qy * qy
          if dd < dmin then dmin = dd end
        end
        if math.sqrt(dmin) * scale >= clear then break end
        start = start + sstep
      end
      gap = math.max(gap, start + 0.5 * MM)
      if len <= gap + 0.1 then return end
      d:line(bx + ux * gap, by + uy * gap, ax + ux * over, ay + uy * over)
    end
    for _, l in ipairs(dim_lines) do
      if l.radius then
        local lab = l.text or (l.diam and ("\195\152 " .. (l.num and vnum(l.num) or fmt(2 * l.r)))
                                       or ("R " .. (l.num and vnum(l.num) or fmt(l.r))))
        if l.inside then
          d:radiusInside(tx(l.cx), ty(l.cy), tx(l.px), ty(l.py), lab)
        else
          local a0 = atan2(l.py - l.cy, l.px - l.cx)
          d:radius(tx(l.cx), ty(l.cy), tx(l.px), ty(l.py), lab, a0 - math.pi, 2 * math.pi)
        end
      elseif l.angle and l.vsw then          -- Vectric-Winkelmass: Bogen wie in VCarve
        d:angleDim(tx(l.vx), ty(l.vy), tx(l[1]), ty(l[2]), tx(l[3]), ty(l[4]),
                   l.text or (l.num and (vnum(l.num):gsub('"$', "") .. "\194\176")) or fmtAng(l.vsw * 180 / math.pi),
                   { a1 = l.vsa, sweep = l.vsw, r = l.vr * scale })
      elseif l.angle then
        local a1 = atan2(l[2] - l.vy, l[1] - l.vx)
        local sw = atan2(l[4] - l.vy, l[3] - l.vx) - a1
        while sw > math.pi do sw = sw - 2 * math.pi end
        while sw <= -math.pi do sw = sw + 2 * math.pi end
        d:angleDim(tx(l.vx), ty(l.vy), tx(l[1]), ty(l[2]), tx(l[3]), ty(l[4]),
                   fmtAng(math.abs(sw) * 180 / math.pi))
      else
        local len = math.sqrt((l[3] - l[1]) ^ 2 + (l[4] - l[2]) ^ 2)
        if len > 0 and #paths > 0 then
          local nx, ny = -(l[4] - l[2]) / len, (l[3] - l[1]) / len
          if l.p1 then                     -- Vectric-Mass: Messpunkte am Bauteil bekannt
            ExtTo(l.p1[1], l.p1[2], l[1], l[2])
            ExtTo(l.p2[1], l.p2[2], l[3], l[4])
          else
            ExtLine(l[1], l[2], nx, ny)
            ExtLine(l[3], l[4], nx, ny)
          end
        end
        d:alignedDim(tx(l[1]), ty(l[2]), tx(l[3]), ty(l[4]), l.text or (l.num and vnum(l.num)) or (fmt(len) .. (l.star and "*" or "")))
      end
    end

    -- 3) Titel, Notiz, Massstab (immer schwarz)
    d:add("0 G 0 g")
    local ytop = page_h - margin
    if title ~= "" then
      ytop = ytop - tfs * 1.4
      d:text(margin, ytop, title, tfs * 1.4, false, "left")
    end
    if note ~= "" then
      ytop = ytop - tfs * 1.5
      d:text(margin, ytop, note, tfs, false, "left")
    end
    if show_scale then
      local ratio = unit_pt / scale
      local r
      if math.abs(ratio - 1) < 0.005 then r = "1:1"
      elseif ratio > 1 then r = "1:" .. string.format("%.2f", ratio):gsub("%.?0+$", "")
      else r = string.format("%.2f", 1 / ratio):gsub("%.?0+$", "") .. ":1" end
      local unit = in_mm and "mm" or T("Zoll", "inch")
      local sep = "   \194\183   "
      local foot = T("Ma\195\159stab ", "Scale ") .. r .. sep ..
                   T("Ma\195\159e in ", "Dimensions in ") .. unit .. sep ..
                   os.date(T("%d.%m.%Y", "%Y-%m-%d"))
      d:text(margin, margin, foot, tfs * 0.8, false, "left")
    end
    local has_star = false
    for _, l in ipairs(dim_lines) do if l.star then has_star = true end end
    if has_star then                         -- Erklaerung zum Stern
      d:text(page_w - margin, margin, T("* automatisch erg\195\164nzt (Vectric-Ma\195\159 nicht lesbar)",
                                         "* added automatically (Vectric dimension not readable)"),
             tfs * 0.8, false, "right")
    end
    d:add("Q")

    local stream = table.concat(s, "\n") .. "\n" .. table.concat(d.s, "\n")
    return { w = page_w, h = page_h, stream = stream }, paths
  end

  -- Seiten (Sheets) aufteilen
  local keys, seen = {}, {}
  for _, c in ipairs(contours) do
    local k = c.sheet
    if k ~= nil and not seen[k] then seen[k] = true; keys[#keys + 1] = k end
  end
  local sheet_method = sheet_probe and ("Objekt." .. sheet_probe) or nil
  -- Objekte liefern keine Seite: probeweise jede Seite aktivieren und neu einlesen
  if not selected_only and #keys <= 1 and #sheet_list > 1 then
    local per, total = {}, #contours
    local differs = false
    for _, sh in ipairs(sheet_list) do
      local okset = pcall(function() job.SheetManager.ActiveSheetId = sh.id end)
      if okset then
        local c2, d2 = CollectContours(job, false, dim_layer, layer_filter)
        per[#per + 1] = { sh = sh, contours = c2, dims = d2 }
        if #c2 ~= total then differs = true end
      end
    end
    pcall(function() job.SheetManager.ActiveSheetId = active_id end)
    if differs then
      contours, dim_lines, keys, seen = {}, {}, {}, {}
      for _, e in ipairs(per) do
        for _, c in ipairs(e.contours) do c.sheet = e.sh.key; contours[#contours + 1] = c end
        for _, l in ipairs(e.dims) do l.sheet = e.sh.key; dim_lines[#dim_lines + 1] = l end
        if #e.contours > 0 then seen[e.sh.key] = true; keys[#keys + 1] = e.sh.key end
      end
      if hide_dims then dim_lines = {} end
      sheet_method = "ActiveSheetId"
    end
  end
  -- Diagnose, falls der Job mehrere Seiten hat, sie aber nicht getrennt werden konnten.
  -- Liefern die Objekte ihre Seite (sheet_method gesetzt), liegt das Exportierte wirklich nur auf
  -- einer Seite (z. B. Layer-Filter) -> keine Diagnose.
  local sheet_diag = nil
  if not selected_only and (#sheet_list > 1 or sheet_mode == 2) and #keys <= 1 and sheet_method == nil then
    local ids = {}
    for i, sh in ipairs(sheet_list) do
      ids[#ids + 1] = ((i > 1 and (i - 1) % 3 == 0) and "\n" or "") .. tostring(sh.key) .. "=" .. tostring(sh.name)
    end
    sheet_diag = T("\n\n--- Seiten-Diagnose (bitte Screenshot senden) ---\n",
                   "\n\n--- Sheet diagnostics (please send a screenshot) ---\n") ..
                 #sheet_list .. T(" Seiten:\n", " sheets:\n") .. table.concat(ids, ", ") ..
                 T("\naktiv: ", "\nactive: ") .. tostring(active_key) ..
                 T("\nSeite je Objekt: ", "\nsheet per object: ") .. tostring(sheet_method) ..
                 (keys[1] ~= nil and (" (" .. tostring(keys[1]) .. ")") or "") ..
                 (sheet_obj_info and ("\n" .. sheet_obj_info) or "")
  end
  table.sort(keys, function(a, b)
    local na, nb = tonumber(a), tonumber(b)
    if na and nb then return na < nb end
    return tostring(a) < tostring(b)
  end)
  local sheet_note = nil
  local groups = {}
  if selected_only or #keys <= 1 then
    groups[1] = { contours = contours, dims = dim_lines, title = title }
  elseif sheet_mode == 2 then
    for n, k in ipairs(keys) do
      local g = { contours = {}, dims = {} }
      for _, c in ipairs(contours) do if c.sheet == k then g.contours[#g.contours + 1] = c end end
      for _, l in ipairs(dim_lines) do if l.sheet == k then g.dims[#g.dims + 1] = l end end
      local sh = SheetForKey(sheet_list, k)
      local sname = sh and sh.name or (T("Seite ", "Sheet ") .. n)
      g.title = (title ~= "") and (title .. " - " .. sname) or sname
      groups[#groups + 1] = g
    end
  else
    local ak = ActiveSheetKey(sheet_list, active_key, keys)
    if ak == nil then
      ak = keys[1]
      sheet_note = T("aktive Seite nicht erkannt - erste Seite exportiert",
                     "active sheet not detected - first sheet exported")
    end
    local g = { contours = {}, dims = {}, title = title }
    for _, c in ipairs(contours) do if c.sheet == ak then g.contours[#g.contours + 1] = c end end
    for _, l in ipairs(dim_lines) do if l.sheet == ak then g.dims[#g.dims + 1] = l end end
    if #g.contours == 0 then
      DisplayMessageBox(T("Auf der aktiven Seite wurden keine Vektoren gefunden.",
                          "No vectors found on the active sheet."))
      return false
    end
    groups[1] = g
    local sh = SheetForKey(sheet_list, ak)
    sheet_note = sheet_note or (T("Seite: ", "Sheet: ") .. (sh and sh.name or tostring(ak)))
    dim_lines = g.dims
  end

  local pages, paths = {}, {}
  for _, g in ipairs(groups) do
    local pg, pp = RenderPage(g.contours, g.dims, g.title)
    if not pg then return false end
    pages[#pages + 1] = pg
    for _, p in ipairs(pp) do paths[#paths + 1] = p end
  end

  -- Speichern
  local fd = { PathName = pdf_path }
  local pv_dir = nil
  if preview then                           -- Vorschau: temporaere Datei, nichts fragen
    pv_dir = os.getenv("TEMP") or os.getenv("TMP") or script_path
    -- jedes Mal ein neuer Dateiname: PDF-Programme (z. B. Edge, Acrobat) zeigen sonst beim erneuten Oeffnen
    -- derselben Datei nur das schon offene Fenster mit dem alten Inhalt.
    -- Alte Vorschauen loeschen (klappt nicht, solange das PDF-Programm sie offen hat -- dann beim naechsten Mal)
    local old = reg:GetString("PreviewFiles", "")
    local keep = {}
    for f in (old .. "|"):gmatch("([^|]*)|") do
      if f ~= "" and not os.remove(f) then keep[#keep + 1] = f end
    end
    fd.PathName = pv_dir .. "\\Vektor_PDF_Vorschau_" .. os.date("%H%M%S") .. ".pdf"
    keep[#keep + 1] = fd.PathName
    while #keep > 20 do table.remove(keep, 1) end
    reg:SetString("PreviewFiles", table.concat(keep, "|"))
  else                                      -- immer nachfragen; der Pfad im Feld ist der Vorschlag
    local sug = (pdf_path ~= "") and pdf_path or T("Zeichnung.pdf", "Drawing.pdf")
    local sdir, sname = SplitPath(sug)
    fd = FileDialog()
    local dir_ok = false
    if sdir ~= "" then dir_ok = pcall(function() fd.InitialDirectory = sdir end) end
    -- ohne InitialDirectory (aeltere VCarve) den ganzen Pfad als Dateinamen vorschlagen
    local fname = (dir_ok and sname ~= "") and sname or sug
    if not fd:FileSave("pdf", fname, T("PDF Dateien", "PDF files") .. " (*.pdf)|*.pdf|") then
      return false
    end
  end
  local ok, err = WritePdf(fd.PathName, pages)
  if preview and not ok then                -- alte Vorschau noch im PDF-Programm offen (gesperrt): anderer Name
    for n = 2, 9 do
      fd.PathName = pv_dir .. "\\Vektor_PDF_Vorschau_" .. os.date("%H%M%S") .. "_" .. n .. ".pdf"
      ok, err = WritePdf(fd.PathName, pages)
      if ok then break end
    end
  end
  -- Diagnose der Vectric-Bemassungen schreiben (Datei wird von Git ignoriert)
  if diag_path and #diag_lines > 0 then
    pcall(function()
      local fh = io.open(diag_path, "w")
      if fh then
        fh:write("Vektor_PDF " .. VersionText() .. "  " .. os.date("%d.%m.%Y %H:%M") ..
                 "  Einheit " .. (in_mm and "mm" or "Zoll") .. "\n")
        fh:write(table.concat(diag_lines, "\n") .. "\n")
        fh:write("--- gezeichnet (nach Auseinanderruecken) ---\n")
        for _, l in ipairs(dim_lines or {}) do
          if not l.angle and not l.radius then
            fh:write(string.format("LINIE %.3f %.3f -> %.3f %.3f  Laenge %.3f\n", l[1], l[2], l[3], l[4],
                     math.sqrt((l[3] - l[1]) ^ 2 + (l[4] - l[2]) ^ 2)))
          end
        end
        fh:close()
      end
    end)
  end
  if ok and preview then                    -- im Standard-PDF-Programm oeffnen, keine Abschlussmeldung
    local opened = pcall(function() os.execute('start "" "' .. fd.PathName .. '"') end)
    if not opened then
      DisplayMessageBox(T("Vorschau gespeichert, konnte aber nicht geoeffnet werden:\n",
                          "Preview saved but could not be opened:\n") .. fd.PathName)
    end
    local pv_other = skipped - skipped_dims   -- auch in der Vorschau melden, wenn etwas fehlt
    if pv_other > 0 then
      DisplayMessageBox(T("Vorschau: ", "Preview: ") .. pv_other ..
        T(" Objekt(e) ohne Vektorform (z. B. Vectric-Text) fehlen im PDF.\n" ..
          "Text vorher in VCarve markieren und \"In Kurven umwandeln\" waehlen.",
          " object(s) without vector shape (e.g. Vectric text) are missing in the PDF.\n" ..
          "Select the text in VCarve first and choose \"Convert to curves\"."))
    end
    return true
  end
  if ok then
    local d = SplitPath(fd.PathName)
    if d ~= "" then reg:SetString("PdfDir", d) end
    reg:SetString("PdfLast", fd.PathName)
  end
  if not ok then
    local hint = ""
    if tostring(err):lower():find("permission") then
      hint = T("\n\nDie Datei ist vermutlich noch in einem PDF-Programm geoeffnet (oder OneDrive synchronisiert sie gerade)."
               .. "\nBitte das PDF schliessen oder einen anderen Dateinamen waehlen.",
               "\n\nThe file is probably still open in a PDF viewer (or OneDrive is syncing it)."
               .. "\nPlease close the PDF or choose a different file name.")
    end
    DisplayMessageBox(T("PDF konnte nicht geschrieben werden:\n", "Could not write PDF:\n") .. tostring(err) .. hint)
    return false
  end

  local msg = G_title .. " v" .. VersionText() .. "\n\n" ..
              T("PDF gespeichert:\n", "PDF saved:\n") .. fd.PathName ..
              "\n\n" .. #paths .. T(" Vektoren, Linienstaerke ", " vectors, line width ") .. NumStr(line_mm) .. " mm"
  if #pages > 1 then
    msg = msg .. "\n" .. #pages .. T(" Seiten (je VCarve-Seite eine PDF-Seite)", " pages (one PDF page per VCarve sheet)")
  elseif sheet_note then
    msg = msg .. "\n" .. sheet_note
  end
  if layer_filter then
    msg = msg .. "\n" .. T("Layer: ", "Layers: ") .. layer_sel:gsub("|", ", ")
  end
  local style_count = 0
  for _ in pairs(used_styles) do style_count = style_count + 1 end
  if style_count > 0 then
    msg = msg .. "\n" .. T("Eigene Linienart / Staerke: ", "Own line type / width: ") .. style_count .. " Layer"
  end
  if sheet_diag then msg = msg .. sheet_diag end
  local n_group = 0
  for _, p in ipairs(paths) do if p.in_group then n_group = n_group + 1 end end
  if #dim_lines > 0 then
    local n_ang = 0
    for _, l in ipairs(dim_lines) do if l.angle then n_ang = n_ang + 1 end end
    msg = msg .. "\n" .. (#dim_lines - n_ang) .. T(" Laengenmass(e), ", " length dimension(s), ") ..
          n_ang .. T(" Winkelmass(e)", " angle dimension(s)") ..
          (vdim_ok > 0 and (T(" - davon ", " - ") .. vdim_ok .. T(" aus Vectric-Bemassungen", " from Vectric dimensions")) or "")
  end
  if dim_each and n_group > 0 then
    if group_mode == 2 then
      msg = msg .. "\n(" .. n_group .. T(" Vektoren in Gruppen - Gruppen als Ganzes bemasst)", " vectors in groups - groups dimensioned as a whole)")
    else
      msg = msg .. "\n(" .. n_group .. T(" Vektoren in Gruppen - ohne Masse, siehe Auto-Einstellungen \"Gruppen\")",
                                          " vectors in groups - not dimensioned, see auto settings \"Groups\")")
    end
  end
  if vdim_leader > 0 then
    msg = msg .. "\n" .. vdim_leader .. T(" Hinweislinie(n) aus Vectric nicht uebernommen.", " Vectric leader(s) not included.")
  end
  if not DIM_API and (vdim_ok + vdim_unsure) > 0 then
    msg = msg .. "\n\n" .. T("Hinweis: In dieser VCarve-Version werden Vectric-Bemassungen aus der Zeichnung erkannt " ..
            "(nicht immer sicher). Ab VCarve 13 werden sie exakt uebernommen.",
            "Note: in this VCarve version Vectric dimensions are recognised from the drawing " ..
            "(not always reliable). From VCarve 13 on they are taken over exactly.")
  end
  if vdim_subst > 0 then
    msg = msg .. "\n\n" .. vdim_subst ..
          T(" Vectric-Bemassung(en) nicht lesbar - durch ein Mass aus der Geometrie ersetzt (im PDF mit * markiert). " ..
            "Bitte kontrollieren.",
            " Vectric dimension(s) not readable - replaced by a dimension from the geometry (marked * in the PDF). " ..
            "Please check.")
  end
  if vdim_unsure - vdim_subst > 0 then
    msg = msg .. "\n\n" .. (vdim_unsure - vdim_subst) ..
          T(" Vectric-Bemassung(en) nicht sicher erkannt - fehlen im PDF (z. B. sehr kleine Masse, " ..
            "bei denen die Zahl groesser ist als das Mass). Tipp: Masse weiter auseinander setzen oder " ..
            "Autobemassung verwenden.",
            " Vectric dimension(s) not recognised reliably - missing in the PDF (e.g. very small dimensions " ..
            "where the value is larger than the dimension). Tip: place dimensions further apart or " ..
            "use auto dimensions.")
  end
  if vec_color == 6 and layer_color_ok == 0 then
    msg = msg .. T("\n\nHinweis: Layerfarben konnten nicht gelesen werden - Linien schwarz gedruckt.",
                   "\n\nNote: layer colours could not be read - lines printed in black.") ..
          "\n(" .. tostring(layer_color_diag) .. ")"
  end
  if straight_bez > 0 then
    msg = msg .. "\n" .. straight_bez .. T(" gerade Kurve(n) als Linie erkannt (werden bemasst)",
          " straight curve(s) recognised as lines (dimensioned)")
  end
  local other = skipped - skipped_dims
  if other > 0 then
    msg = msg .. "\n\n" .. other .. T(" Objekt(e) ohne Vektorform (z. B. Vectric-Text) wurden uebersprungen." ..
          "\nText vorher in VCarve markieren und \"In Kurven umwandeln\" waehlen.",
          " object(s) without vector shape (e.g. Vectric text) were skipped." ..
          "\nSelect the text in VCarve first and choose \"Convert to curves\".")
  end
  if bezier_fallback > 0 then
    msg = msg .. T("\n\nHinweis: ", "\n\nNote: ") .. bezier_fallback ..
          T(" Bezier-Kurve(n) konnten nicht gelesen werden und wurden als Gerade gezeichnet." ..
            "\n\n--- Diagnose (bitte Screenshot senden) ---\n",
            " Bezier curve(s) could not be read and were drawn as straight lines." ..
            "\n\n--- Diagnostics (please send a screenshot) ---\n") ..
          tostring(bezier_info)
  end
  DisplayMessageBox(msg)
  return true
  end   -- Export

  export_fn = Export
  local dialog_ok = dialog:ShowDialog()
  SaveWindowState(reg, dialog)
  -- Bildschirmgroesse merken (auch bei Abbrechen), damit das Fenster beim naechsten Mal passt
  local sw = tonumber(dialog:GetTextField("ScrW") or "")
  local sh = tonumber(dialog:GetTextField("ScrH") or "")
  if sw and sw > 300 then reg:SetInt("ScreenW", math.floor(sw)) end
  if sh and sh > 300 then reg:SetInt("ScreenH", math.floor(sh)) end
  export_fn = nil
  if not dialog_ok then return false end
  return Export(false)
end
