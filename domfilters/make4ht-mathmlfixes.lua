local log = logging.new("mathmlfixes")

local mathml_chardata = require "make4ht-mathml-char-def"

-- <mglyph> should be inside <mi>, so we don't process it 
-- even though it is  a token element
local token = {"mi", "mn", "mo", "mtext", "mspace", "ms"}
local token_elements = {}
for _, tok in ipairs(token) do token_elements[tok] = true end

-- helper functions to support MathML elements with prefixes (<mml:mi> etc).
--
local function get_element_name(el)
  -- return element name and xmlns prefix
  local name = el:get_element_name()
  if name:match(":") then
    local prefix, real_name =  name:match("([^%:]+):?(.+)")
    return real_name, prefix
  else
    return name
  end
end

local function get_attribute(el, attr_name)
  -- attributes can have the prefix, but sometimes they don't have it
  -- so we need to catch both cases
  local _, prefix = get_element_name(el)
  prefix = prefix or ""
  return el:get_attribute(attr_name) or el:get_attribute(prefix .. ":" .. attr_name)
end

local function get_new_element_name(name, prefix)
  return prefix and prefix .. ":" .. name or name
end

local function update_element_name(el, name, prefix)
  local newname = get_new_element_name(name, prefix)
  el._name = newname
end

local function create_element(el, name, prefix, attributes)
  local attributes = attributes or {}
  local newname = get_new_element_name(name, prefix)
  return el:create_element(newname, attributes)
end

local function element_pos(el)
  local pos, count = 0, 0
  for _, node in ipairs(el:get_siblings()) do
    if node:is_element() then
      count = count + 1
      if node == el then
        pos = count
      end
    end
  end
  return pos, count
end

-- test if element is the first element in the current element list
local function is_first_element(el)
  local pos, count = element_pos(el)
  return pos == 1 
end

-- test if element is the last element in the current element list
local function is_last_element(el)
  local pos, count = element_pos(el)
  return pos == count
end



local function is_token_element(el)
  local name, prefix = get_element_name(el)
  return token_elements[name], prefix
end


local function is_number(text)
  return tonumber(text) ~= nil
end

local function is_alpha(text)
  return text:match("%a") ~= nil
end

local function fix_token_elements(el)
  -- find token elements that are children of other token elements
  if is_token_element(el) then
    local parent = el:get_parent()
    local is_parent_token, prefix = is_token_element(parent)
    if is_parent_token then
      -- change top element in nested token elements to mstyle
      update_element_name(parent, "mstyle", prefix)
    end
  end
end

local function fix_nested_mstyle(el)
  -- the <mstyle> element can be child of token elements
  -- we must exterminate it
  local el_name = get_element_name(el)
  if el_name == "mstyle" then
    local parent = el:get_parent()
    if is_token_element(parent) then
      -- if parent doesn't have the mathvariant attribute copy it from <mstyle>
      if not parent:get_attribute("mathvariant") then
        local mathvariant = el:get_attribute("mathvariant") 
        parent._attr = parent._attr or {}
        parent:set_attribute("mathvariant", mathvariant)
      end
      -- copy the contents of <mstyle> to the parent element
      parent._children = el._children
    end
  end
end

-- classify one Unicode character found directly inside <mrow>
local function get_char_type(code)
  local char = utf8.char(code)
  if char:match("^%s$") or code == 0xA0 then
    return "space"
  elseif (code >= 0x30 and code <= 0x39)      -- ASCII digits
    or (code >= 0x1D7CE and code <= 0x1D7FF) -- mathematical digits
  then
    return "mn"
  elseif (code < 128 and char:match("^%a$"))
    or (code >= 0xC0 and code <= 0x24F and code ~= 0xD7 and code ~= 0xF7) -- accented Latin, without × and ÷
    or (code >= 0x370 and code <= 0x3FF)     -- Greek
    or (code >= 0x400 and code <= 0x4FF)     -- Cyrillic
    or (code >= 0x2100 and code <= 0x214F)   -- letterlike symbols (ℝ, ℓ, ...)
    or (code >= 0x1D400 and code <= 0x1D7CB) -- mathematical alphabets
  then
    return "mi"
  elseif code >= 0x300 and code <= 0x36F then
    return "combining"
  end
  return "mo"
end

-- split text to a list of {name = "mi"|"mn"|"mo"|"space", text = "..."}
-- letters, digits and spaces are grouped, every operator is a separate token
local function tokenize_mrow_text(text)
  local chars = {}
  for _, code in utf8.codes(text) do chars[#chars + 1] = code end
  local tokens = {}
  local last -- token which can be extended by the next character
  for i, code in ipairs(chars) do
    local char = utf8.char(code)
    local typ = get_char_type(code)
    -- decimal point between two digits is part of the number
    if char == "." and last and last.name == "mn" 
      and chars[i+1] and get_char_type(chars[i+1]) == "mn" 
    then
      typ = "mn"
    end
    if last and (typ == "combining" or (typ == last.name and typ ~= "mo")) then
      last.text = last.text .. char
    else
      last = {name = typ == "combining" and "mo" or typ, text = char}
      tokens[#tokens + 1] = last
    end
  end
  return tokens
end

-- wrap all direct text content of <mrow> in <mi>, <mn> or <mo> elements
-- whitespace is preserved as text nodes
local function process_mrow(el, prefix)
  local newchildren = {}
  for _, child in ipairs(el:get_children()) do 
    local text = child:is_text() and child:get_text()
    if text and not text:match("^%s*$") then
      for _, token in ipairs(tokenize_mrow_text(text)) do
        local new
        if token.name == "space" then
          new = el:create_text_node(token.text)
        else
          new = create_element(el, token.name, prefix)
          new:add_child_node(new:create_text_node(token.text))
        end
        new._parent = el
        table.insert(newchildren, new)
      end
    else
      -- elements, comments and whitespace are kept as they are
      table.insert(newchildren, child)
    end
  end
  el._children = newchildren
end

local function trim(text)
  return (text:gsub("^%s+", ""):gsub("%s+$", ""))
end

local function is_blank(text)
  return text:match("^%s*$") ~= nil
end

local function contains_only_text(el)
  -- detect if element contains only text
  local elements = 0
  local text     = 0
  local children = el:get_children() or {}
  for _ , child in ipairs(children) do
    if child:is_text() then text = text + 1
    elseif child:is_element() then elements = elements + 1
    end
  end
  return text > 0 and elements == 0
end

local script_elements = {msub=true, msup=true, msubsup=true, munder=true, mover=true, munderover=true}

-- attributes that are allowed in <mo>, but not in <mrow>
local operator_attributes = {}
for _, name in ipairs {"accent", "fence", "form", "largeop", "lspace", "mathvariant", "maxsize", "minsize",
  "movablelimits", "rspace", "separator", "stretchy", "symmetric"}
do
  operator_attributes[name] = true
end

-- <mi> and <mo> can contain only text (and <mglyph>). return true if el contains other elements,
-- so it must be changed to <mrow>. there are two exceptions, which are fixed later:
-- text with one font change (fix_nested_mstyle) and one token element in <mi> (fix_token_elements)
local function needs_mrow(el)
  local elements, text = {}, false
  for _, child in ipairs(el:get_children()) do
    if child:is_element() and get_element_name(child) ~= "mglyph" then
      table.insert(elements, child)
    elseif child:is_text() and not is_blank(child:get_text()) then
      text = true
    end
  end
  local first = elements[1]
  if not first then return false end
  if #elements > 1 or text then return true end
  local name = get_element_name(first)
  local is_font_change = name == "mstyle" and contains_only_text(first)
  local is_nested_token = get_element_name(el) == "mi" and is_token_element(first)
  return not (is_font_change or is_nested_token)
end

-- spaces and invisible function application don't count as content
local function has_content(node)
  if node:is_text() then return not is_blank(node:get_text()) end
  return node:is_element() and get_element_name(node) ~= "mspace" and trim(node:get_text()) ~= "\u{2061}"
end

-- can be the text placed in one <mo>? it must be one symbol, one word, or just operators, like :=
local function is_operator_text(text)
  local typ
  for _, token in ipairs(tokenize_mrow_text(trim(text))) do
    if typ and (typ ~= "mo" or token.name ~= "mo") then return false end
    typ = token.name
  end
  return true
end

-- find the operator in contents of \mathrel or \mathbin and change it to <mo> with the given attributes.
-- it is the base of scripts and accents, and it must be <mo> even if it is a letter, to get correct spacing.
-- if there are more elements in a row, like in (a+b)^2, there is no single operator, so we don't change anything
local function base_to_operator(el, attributes)
  local name, prefix = get_element_name(el)
  local base, pos
  for i, child in ipairs(el:get_children()) do
    if has_content(child) then
      if base then return end
      base, pos = child, i
      -- other children are scripts
      if script_elements[name] then break end
    end
  end
  if not base then return end
  if base:is_element() and not is_token_element(base) then
    local base_name = get_element_name(base)
    if script_elements[base_name] or base_name == "mrow" or base_name == "mstyle" then
      base_to_operator(base, attributes)
    end
    return
  end
  local text = trim(base:get_text())
  if base:is_text() then
    if not is_operator_text(text) then return end
    base = create_element(el, "mo", prefix)
    base:add_child_node(base:create_text_node(text))
    base._parent = el
    el._children[pos] = base
  elseif not contains_only_text(base) then
    return
  end
  local is_letter = get_element_name(base) ~= "mtext" and utf8.len(text) == 1
    and get_char_type(utf8.codepoint(text)) == "mi"
  update_element_name(base, "mo", prefix)
  -- one letter is italic in <mi>, but not in <mo>
  local mathvariant = base:get_attribute("mathvariant")
  if mathvariant == "normal" then
    base._attr.mathvariant = nil
  elseif not mathvariant and is_letter and name ~= "mstyle" then
    base:set_attribute("mathvariant", "italic")
    -- fix_mathml_chars was already executed, so we need to replace the character here
    local styles = mathml_chardata[utf8.codepoint(text)]
    if settings.output_format ~= "odt" and styles and styles.italic then
      base._children = {base:create_text_node(utf8.char(styles.italic))}
    end
  end
  for key, value in pairs(attributes) do base:set_attribute(key, value) end
end

local function fix_mathclass_children(el)
  -- code like $a \mathrel{\widetilde{\in}} b$ will produce <mo> element for the \mathrel command
  -- it will contain child elements, which is illegal, so we need to change it to mrow
  -- the math class processing is also off, so we need to fix these children too
  local el_name, prefix = get_element_name(el)
  if (el_name == "mo" or el_name == "mi") and needs_mrow(el) then
    -- move operator attributes from the new <mrow> to the actual operator. it needs class too
    local mrow_attributes, mo_attributes = {}, {class = get_attribute(el, "class")}
    for key, value in pairs(el._attr or {}) do
      local is_operator_attribute = operator_attributes[key:match("[^:]*$")]
      local target = is_operator_attribute and mo_attributes or mrow_attributes
      target[key] = value
    end
    -- other commands than \mathrel, \mathbin etc. don't set class
    if el_name == "mo" and mo_attributes.class then base_to_operator(el, mo_attributes) end
    el._attr = mrow_attributes
    update_element_name(el, "mrow", prefix)
    el_name = "mrow"
  end
  if el_name == "mrow" then
    -- <mrow> cannot contain text directly, wrap it in token elements
    process_mrow(el, prefix)
  end
end

local function fix_mathvariant(el)
  -- set mathvariant of <mi> that is child of <mstyle> to have the same value
  local function find_mstyle(x)
    -- find if element has <mstyle> parent, and its value of mathvariant
    if not x:is_element() then
      return nil
    elseif get_element_name(x) == "mstyle" then 
      return x:get_attribute("mathvariant")
    else
      return find_mstyle(x:get_parent())
    end
  end
  if get_element_name(el) == "mi" then
    -- process only <mi> that have mathvariant set
    local oldmathvariant = el:get_attribute("mathvariant")
    if oldmathvariant then
      local mathvariant = find_mstyle(el:get_parent())
      if mathvariant then
        el:set_attribute("mathvariant", mathvariant)
      end
    end
  end
end

-- check if <mstyle> element contains direct text. in that case, add
-- <mtext>
local function fix_missing_mtext(el)
  if el:get_element_name() == "mstyle" and contains_only_text(el) then
    -- add child <mtext>
    log:debug("mstyle contains only text: " .. el:get_text())
    -- copy the current mode, change it's element name to mtext and add it as a child of <mstyle>
    local copy = el:copy_node()
    copy._name = "mtext"
    copy._parent = el
    el._children = {copy}
  end
end

local function is_radical(el)
  local radicals = {msup=true, msub=true, msubsup=true}
  return radicals[el:get_element_name()]
end

local function get_mrow_child(el)
  local get_first = function(x) 
    local children = x:get_children() 
    return children[1]
  end
  local first = get_first(el)
  -- either return first child, and if the child is <mrow>, return it's first child
  if first and first:is_element() then
    if first:get_element_name() == "mrow" then
      return get_first(first), first
    else
      return first
    end
  end
end

local function fix_radicals(el)
  if is_radical(el) then
    local first_child, mrow = get_mrow_child(el)
    -- if the first child is only one character long, it is possible that there is a problem
    if first_child and string.len(first_child:get_text()) == 1 then
      local name = first_child:get_element_name() 
      local siblings = el:get_siblings()
      local pos = el:find_element_pos()
      -- it doesn't make sense to do any further processing if the element is at the beginning
      if pos == 1 then return end
      if name == "mo" then
        for i = pos, 1,-1 do
        end

      end
    end

  end
end

-- put <mrow> as child of <math> if it already isn't here
local allowed_top_mrow = {
  math=true
}
local function top_mrow(math)
  local children = math:get_children()
  local put_mrow = false
  -- don't process elements with one or zero children
  -- don't process elements that already are mrow
  local parent = math:get_parent()
  local parent_name
  if parent then parent_name = get_element_name(parent) end
  local current_name, prefix = get_element_name(math)
  if #children < 2 or not allowed_top_mrow[current_name] or current_name == "mrow" or parent_name == "mrow" then return nil end
  local mrow_count = 0
  for _,v in ipairs(children) do
    if v:is_element() and is_token_element(v) then
      put_mrow = true
      -- break
    elseif v:is_element() and get_element_name(v) == "mrow" then
      mrow_count = mrow_count + 1
    end
  end
  if not put_mrow and get_element_name(math) == "math" and mrow_count == 0 then
    -- put at least one <mrow> to each <math>
    put_mrow = true
  end
  if put_mrow then
    local newname = get_new_element_name("mrow", prefix)
    local mrow = math:create_element(newname)
    for _, el in ipairs(children) do
      mrow:add_child_node(el)
    end
    math._children = {mrow}
  end

end

local function get_fence(el, attr, form)
  -- convert fence attribute to <mo> element
  -- attr: open | close
  -- form: prefix | postfix
  local char = el:get_attribute(attr)
  local mo 
  if char then
    local name, prefix = get_element_name(el)
    local newname = get_new_element_name("mo", prefix)
    mo = el:create_element(newname, {fence="true", form = form})
    mo:add_child_node(mo:create_text_node(char))
  end
  return mo
end


local function fix_mfenced(el)
  -- TeX4ht uses in some cases <mfenced> element which is deprecated in MathML.
  -- Firefox doesn't support it already.
  local name, prefix = get_element_name(el)
  if name == "mfenced" then
    -- we must replace it by <mrow><mo>start</mo><mfenced children...><mo>end</mo></mrow>
    local open = get_fence(el, "open", "prefix")
    local close = get_fence(el, "close", "postfix")
    -- there can be also separator attribute, but it is not used in TeX4ht
    -- change <mfenced> to <mrow> and remove all attributes
    local newname = get_new_element_name("mrow", prefix)
    el._name = newname
    el._attr = {}
    -- open must be first child, close needs to be last
    if open then el:add_child_node(open, 1) end
    if close then el:add_child_node(close) end
  end
end

local function is_fence(el)
  return get_element_name(el) == "mo" and el:get_attribute("fence") == "true"
end

local function fix_mo_to_mfenced(el)
  -- LibreOffice NEEDS <mfenced> element. so we need to convert <mrow><mo fence="true">
  -- to <mfenced>. ouch.
  if is_fence(el) then
    local parent = el:get_parent()
    local open = el:get_text():gsub("%s*", "") -- convert mo content to text, so it can be used in 
    -- close needs to be the last element in the sibling list of the current element
    local siblings = el:get_siblings()
    el:remove_node() -- we don't need this element anymore
    local close
    for i = #siblings, 1, -1 do
      last = siblings[i]
      if last:is_element() then
        if is_fence(last) then -- set close attribute only if the last element is fence
          close = last:get_text():gsub("%s*", "")
          last:remove_node() -- remove <mo>
        end
        break -- break looping over elements once we find last element
      end 
    end
    -- convert parent <mrow> to <mfenced>
    local _, prefix = get_element_name(parent)
    local newname = get_new_element_name("mfenced", prefix)
    parent._name = newname
    parent._attr = {open = open, close = close}
  end
end

-- elements whose children form a horizontal list. we can join nodes only there,
-- in elements like <msup> or <mfrac> every child has its own meaning
local row_elements = {
  math=true, mrow=true, mstyle=true, mtd=true, msqrt=true, 
  mpadded=true, mphantom=true, menclose=true, merror=true
}
local minus_signs = {["−"]=true, ["-"]=true}
-- minus which follows these operators is binary
local closing_operators = {
  [")"]=true, ["]"]=true, ["}"]=true, ["⟩"]=true, ["⌋"]=true, ["⌉"]=true,
  ["|"]=true, ["‖"]=true, ["!"]=true, ["′"]=true, ["%"]=true
}
local large_operators = {["∑"]=true, ["∏"]=true, ["∫"]=true, ["∮"]=true, ["⋃"]=true, ["⋂"]=true}

local function is_element_named(node, name)
  return node ~= nil and node:is_element() and get_element_name(node) == name
end

-- is minus sign which follows the prev node unary?
local function is_unary_context(prev)
  if not prev then return true end
  if not prev:is_element() then return false end
  local name = get_element_name(prev)
  if name == "mo" then
    return get_attribute(prev, "form") ~= "postfix" and not closing_operators[trim(prev:get_text())]
  elseif script_elements[name] then
    -- sum or integral with limits
    local base = prev:get_children()[1]
    return base ~= nil and large_operators[trim(base:get_text())] == true
  end
  return false
end

local function set_text(el, text)
  el._children = {}
  el:add_child_node(el:create_text_node(text))
end

local function fix_numbers(el)
  -- convert <mn>1</mn><mo>.</mo><mn>3</mn> to <mn>1.3</mn>
  -- and <mo>−</mo><mn>1</mn> to <mn>−1</mn>
  if not el:is_element() or not row_elements[get_element_name(el)] then return end
  -- ignore whitespace, comments and spacing elements
  local nodes = {}
  for _, child in ipairs(el:get_children()) do
    if (child:is_element() and get_element_name(child) ~= "mspace")
      or (child:is_text() and not child:get_text():match("^%s*$"))
    then
      table.insert(nodes, child)
    end
  end
  -- join decimal numbers first
  local i = 1
  while i <= #nodes do
    local n, dot, decimal = nodes[i], nodes[i+1], nodes[i+2]
    if is_element_named(n, "mn") and is_element_named(dot, "mo") 
      and get_attribute(dot, "class") == "MathClass-punc" and trim(dot:get_text()) == "."
      and is_element_named(decimal, "mn")
    then
      local newnumber = trim(n:get_text()) .. "." .. trim(decimal:get_text())
      log:debug("Joining numbers: " .. newnumber)
      set_text(n, newnumber)
      dot:remove_node()
      decimal:remove_node()
      table.remove(nodes, i+2)
      table.remove(nodes, i+1)
    end
    i = i + 1
  end
  -- join unary minus with the following number
  for i, n in ipairs(nodes) do
    local minus = nodes[i-1]
    if is_element_named(n, "mn") and minus 
      and (minus:is_text() or get_element_name(minus) == "mo")
      and minus_signs[trim(minus:get_text())]
      and is_unary_context(nodes[i-2])
    then
      set_text(n, "−" .. trim(n:get_text()))
      minus:remove_node()
    end
  end
end


local function just_operators(list)
  -- count <mo> and return true if list contains just them
  local mo = 0
  for _, x in ipairs(list) do
    if get_element_name(x) == "mo" then mo = mo + 1 end
  end
  return mo
end


local function fix_operators(x)
  -- change <mo> elements that are only children of any element to <mi>
  -- this fixes issues in LibreOffice with a^{*}
  -- I hope it doesn't introduce different issues
  -- process only <mo>
  local el_name, prefix = get_element_name(x)
  if el_name ~= "mo" then return nil end
	-- ignore whitespace and removed nodes
	local siblings = {}
	for _, node in ipairs(x:get_siblings()) do
		if node:is_element() or (node:is_text() and not node:get_text():match("^%s*$")) then
			siblings[#siblings+1] = node
		end
	end
	-- test if current element list contains only <mo>
	if just_operators(siblings) == #siblings then
		if #siblings == 1 then
      if not x:get_attribute("stretchy") then
        -- one <mo> translates to <mtext>
        local newname = get_new_element_name("mtext", prefix)
        x._name = newname
        log:debug("changing one <mo> to <mtext>: " .. x:get_text())
        -- I think we should use <mi>, but LO incorrectly renders it in <msubsup>,
        -- even if we use the mathvariant="normal" attribute. <mtext> works, so
        -- we use that instead.
        -- x:set_attribute("mathvariant", "normal")
      end
		else
			-- multiple <mo> translate to <mtext>
			local text = {}
			for _, el in ipairs(siblings) do
				text[#text+1] = el:get_text()
			end
			-- replace first <mo> text with concetanated text content
			-- of all <mo> elements
			x._children = {}
      local newtext = table.concat(text)
			local text_el = x:create_text_node(newtext)
      log:debug("changing <mo> to <mtext>: " .. newtext)
      x:add_child_node(text_el)
      -- change <mo> to <mtext>
      local newname = get_new_element_name("mtext", prefix)
      x._name = newname
      -- remove subsequent <mo>
      for i = 2, #siblings do
        siblings[i]:remove_node()
      end
    end
  end
end

local function get_third_parent(el)
  local first = el:get_parent()
  if not first then return nil end
  local second = first:get_parent()
  if not second then return nil end
  return second:get_parent()
end

local function add_space(el, pos)
  local parent = el:get_parent()
  local name, prefix = get_element_name(el)
  local space = create_element(parent, "mspace", prefix)
  space:set_attribute("width", "0.3em")
  parent:add_child_node(space, pos)
end

local function fix_dcases(el)
	-- we need to fix spacing in dcases* environments
	-- when you use something like:
	-- \begin{dcases*}
	-- 1 & if $a=b$ then
	-- \end{dcases*}
	-- the spaces around $a=b$ will be missing
	-- we detect if the <mtext> elements contains spaces that are collapsed by the browser, and add explicit <mspace>
	-- elements when necessary
	if el:get_element_name() == "mtext" then
		local parent = get_third_parent(el)
		if parent and parent:get_element_name() == "mtable" and parent:get_attribute("class") == "dcases-star" then
			local text = el:get_text()
			local pos = el:find_element_pos()
			if pos == 1 and text:match("%s$") then 
				add_space(el, 2)
			elseif text:match("^%s") and not el._used then
				add_space(el, pos)
				-- this is necessary to avoid infinite loop, we mark this element as processed
				el._used = true
			end
		end
	end
end

local function is_empty_row(el)
  -- empty row should contain only one <mtd>
  local count = 0
  if el:get_text():match("^%s*$") then
    for _, child in ipairs(el:get_children()) do
      if child:is_element() then count = count + 1 end
    end
  else
    -- row is not empty if it contains any text
    return false
  end
  -- if there is one or zero childrens, then it is empty row
  return count < 2
end


local function delete_last_empty_mtr(el)
  -- arrays sometimes contain last empty row, which causes rendering issues,
  -- so we should remove them
  local el_name, prefix = get_element_name(el)
  if el_name == "mtr" 
    and get_attribute(el, "class") == "array-row" 
    and is_last_element(el)
    and is_empty_row(el)
  then
    el:remove_node()
  end

end


local function fix_mtable_hlines(mtable)
  -- TeX4ht adds <mtr class="hline"> for hlines. we need to remove these <mtr> elements and construct 
  -- correct "rowlines" attribute for horizontal lines
  local hlines = {}
  local rowlines = {}
  local styles = {}
  local el_name, prefix = get_element_name(mtable)
  -- process only <mtable> elements
  if el_name ~= "mtable" or  mtable:get_attribute("rowlines") then
    -- if rowlines attribute is already set, we don't need to do anything
    return
  end
  local mtrs = mtable:query_selector("mtr")
  for count, mtr in ipairs(mtrs) do
    local hline = mtr:get_attribute("class")
    if hline and hline == "array-hline" then
      table.insert(hlines, "hline")
      -- we need to remove <mtr> elements that represent hlines, hlines will be displayed using the rowlines attribute
      mtr:remove_node()
    elseif count == #mtrs and hline == "array-row" and is_empty_row(mtr) then
      -- ignore empty row that is inserted if \hline is at the end of the array
      mtr:remove_node()
    else
      -- just keep the track of normal lines
      table.insert(hlines, "")
    end
  end
  -- now we need to construct rowlines attribute
  for i, el in ipairs(hlines) do
    if el == "hline" then
      -- rowlines are used only inside the array. at the start and at the end, we need to use CSS
      if i == 1 then
        table.insert(styles, "border-top: 1px solid black;")
      elseif i == #hlines then
        table.insert(styles, "border-bottom: 1px solid black;")
      else
        table.insert(rowlines, "solid")
      end
    else
      -- we need to detect rows that weren't separated by hlines. in that case, we need to insert none to rowlines
      if i > 1 then
        if hlines[i-1] ~= "hline" then table.insert(rowlines, "none") end
      end
    end
  end
  -- empty rowlines attribute is invalid, so set the attributes only when we have some values
  if #rowlines > 0 then
    mtable:set_attribute("rowlines", table.concat(rowlines, " "))
  end
  if #styles > 0 then
    local style = mtable:get_attribute("style") or ""
    mtable:set_attribute("style", style .. table.concat(styles, " "))
  end
end


local function fix_rel_mo(el)
  -- this is necessary for LibreOffice. It has a problem with relative <mo> that are
  -- first childs in an element list. This often happens in equations, where first
  -- element in a table column is an operator, like non-equal-, less-than etc.
  local el_name, prefix = get_element_name(el)
  if el_name == "mo" 
     and not get_attribute(el, "fence") -- ignore fences
     and not get_attribute(el, "form")  -- these should be also ignored
     and not get_attribute(el, "accent") -- and accents too
  then
    local parent = el:get_parent()
    -- don't add <mrow> to elements like <msup>, it would change number of their arguments
    if not row_elements[get_element_name(parent)] then return end
    -- single <mo> will be changed to <mtext> by fix_operators, don't wrap it
    local _, count = element_pos(el)
    if count == 1 and not get_attribute(el, "stretchy") then return end
    if is_first_element(el) then
      local mrow = create_element(parent, "mrow", prefix)
      parent:add_child_node(mrow, 1)
    elseif is_last_element(el) then
      local mrow = create_element(parent, "mrow", prefix)
      parent:add_child_node(mrow)
    end
  end

end

local uchar = utf8.char
local ucodes = utf8.codes

-- current version of MathML doesn't support the mathvariant attribute, so we need to replace unicode characters with the corresponding base code for the current font style
local function replace_characters(math, current_style)
  -- recursively loop over all the children of the math element and replace the unicode characters with the corresponding base code for the current font style
  for _, child in ipairs(math:get_children()) do
    if child:is_text() then
      local text = child:get_text()
      local new_text = {}
      for _ ,char in ucodes(text) do
        -- replace the unicode characters with the corresponding base code for the current font style
        local code = mathml_chardata[char]
        if code then
          local new_char = code[current_style] or char
          table.insert(new_text, uchar(new_char))
        else
          table.insert(new_text, uchar(char))
        end
      end
      child._text = table.concat(new_text)
    elseif child:is_element() then
      local current_style = child:get_attribute("mathvariant") or current_style
      replace_characters(child, current_style)
    end
  end
end

local function fix_mathml_chars(el)
  local el_name, _ = get_element_name(el)
  if el_name == "math" then
    replace_characters(el, "normal")
  end
end


local function fix_intent(mrow)
  -- put the intent or arg attribute on a child element if mrow with these attributes contain only single child node 
  local element_name, _ = get_element_name(mrow)
  if element_name ~= "mrow" then
    return nil
  end
  local intent = get_attribute(mrow,"intent")
  local arg = get_attribute(mrow, "arg")
  if intent or arg then
    local children = mrow:get_children()
    local first_child = children[1]
    -- if there is only one child, we can set the attributes on it and remove mrow
    if #children == 1 and first_child:is_element() then
      local parent = mrow:get_parent()
      -- replace the mrow with its single child
      local pos = mrow:find_element_pos()
      parent._children[pos] = first_child
      -- now set the attributes on the child element
      first_child:set_attribute("arg", arg)
      first_child:set_attribute("intent", intent)
    end
  end
end


return function(dom)
  dom:traverse_elements(function(el)
    if settings.output_format ~= "odt" then
      -- LibreOffice needs <mfenced>, but Firefox doesn't
      fix_mfenced(el)
    else
      fix_mo_to_mfenced(el)
      fix_rel_mo(el)
    end
    fix_mtable_hlines(el)
    fix_radicals(el)
    fix_mathclass_children(el)
    fix_token_elements(el)
    fix_nested_mstyle(el)
    fix_missing_mtext(el)
    fix_numbers(el)
    if settings.output_format == "odt" then
      fix_operators(el)
    end
    fix_mathvariant(el)
    if settings.output_format ~= "odt" then
      -- ODT needs older MathML version
      fix_mathml_chars(el)
    end
    fix_dcases(el)
    fix_intent(el)
    top_mrow(el)
    delete_last_empty_mtr(el)
  end)
  return dom
end

