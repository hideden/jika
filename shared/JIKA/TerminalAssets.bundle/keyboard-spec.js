// Shared by the app keyboards and the standalone layout previews.
window.jikaKeyboardSpec = {
  "defaults": {"portrait": "compact", "landscape": "compact"},
  "familyByWidth": [{"max": 449, "family": "c10"}, {"max": 559, "family": "c12"}, {"family": "c15"}],
  "closedRow": ["OpenCustom", "OpenSystem", "Dictation", "Paste", "Esc", "Tab", "ShiftTab", "Left", "Down", "Up", "Right", "Enter"],
  "families": {
    "c10": {"columns": 10, "rows": [
      {"fullOnly": true, "keys": ["Esc", {"k": "Tab", "d": "ShiftTab"}, "~", "@", "|", "&", "<", ">", {"k": "/", "d": "?"}, {"k": "-", "d": "_"}]},
      {"fullOnly": true, "keys": ["1", "2", "3", "4", "5", "6", "7", "8", "9", "0"]},
      {"keys": [{"k": "q", "d": "!", "compactUp": "1"}, {"k": "w", "d": "@", "compactUp": "2"}, {"k": "e", "d": "#", "compactUp": "3"}, {"k": "r", "d": "$", "compactUp": "4"}, {"k": "t", "d": "%", "compactUp": "5"}, {"k": "y", "d": "^", "compactUp": "6"}, {"k": "u", "d": "&", "compactUp": "7"}, {"k": "i", "d": "*", "compactUp": "8"}, {"k": "o", "d": "(", "compactUp": "9"}, {"k": "p", "d": ")", "compactUp": "0"}]},
      {"keys": [{"k": "a", "d": ";", "u": "-"}, {"k": "s", "d": ":", "u": "_"}, {"k": "d", "d": "'", "u": "/"}, {"k": "f", "d": "\"", "u": "?"}, {"k": "g", "d": "<"}, {"k": "h", "d": ">"}, {"k": "j", "d": "["}, {"k": "k", "d": "]", "u": ","}, {"k": "l", "d": "\\", "u": "."}, "Backspace"]},
      {"keys": [{"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, {"k": "Up", "d": "PageUp", "compact": "CursorPad"}, {"k": "Enter", "w": 2}]},
      {"id": "bottom", "keys": ["Hide", "System", {"k": "Ctrl", "d": "Alt"}, {"k": "Space", "w": 2}, "Shift", {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"], "compactKeys": ["Hide", "System", "Esc", {"k": "Tab", "d": "ShiftTab"}, {"k": "Space", "w": 2}, {"k": "Ctrl", "d": "Alt"}, "Shift", "PagePad", "NumberRow"]}
    ]},
    "c12": {"columns": 12, "rows": [
      {"fullOnly": true, "keys": ["Esc", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", {"k": "=", "d": "+"}]},
      {"keys": [{"k": "`", "d": "~", "compact": "Esc"}, {"k": "q", "d": "!", "compactUp": "1"}, {"k": "w", "d": "@", "compactUp": "2"}, {"k": "e", "d": "#", "compactUp": "3"}, {"k": "r", "d": "$", "compactUp": "4"}, {"k": "t", "d": "%", "compactUp": "5"}, {"k": "y", "d": "^", "compactUp": "6"}, {"k": "u", "d": "&", "compactUp": "7"}, {"k": "i", "d": "*", "compactUp": "8"}, {"k": "o", "d": "(", "compactUp": "9"}, {"k": "p", "d": ")", "compactUp": "0"}, "Backspace"]},
      {"keys": [{"k": "Tab", "d": "ShiftTab"}, {"k": "a", "d": ";"}, {"k": "s", "d": ":"}, {"k": "d", "d": "'"}, {"k": "f", "d": "\""}, {"k": "g", "d": "<"}, {"k": "h", "d": ">"}, {"k": "j", "d": "["}, {"k": "k", "d": "]"}, {"k": "l", "d": "\\"}, {"k": "-", "d": "_"}, {"k": "/", "d": "?"}]},
      {"keys": ["Shift", {"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, {"k": ".", "d": ","}, {"k": "Up", "d": "PageUp"}, {"k": "Enter", "w": 2}]},
      {"id": "bottom", "keys": ["Hide", "System", {"k": "Ctrl", "d": "Alt"}, {"k": "Space", "w": 4}, {"k": "Ctrl", "d": "Alt"}, {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"]}
    ]},
    "c15": {"columns": 15, "rows": [
      {"fullOnly": true, "keys": ["Esc", "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", {"k": "=", "d": "+"}, {"k": "|", "d": "\\"}, {"k": "Backspace", "w": 2}]},
      {"keys": [{"k": "Tab", "d": "ShiftTab", "compact": "Esc"}, {"k": "`", "d": "~", "compact": {"k": "Tab", "d": "ShiftTab"}}, {"k": "q", "d": "!", "compactUp": "1"}, {"k": "w", "d": "@", "compactUp": "2"}, {"k": "e", "d": "#", "compactUp": "3"}, {"k": "r", "d": "$", "compactUp": "4"}, {"k": "t", "d": "%", "compactUp": "5"}, {"k": "y", "d": "^", "compactUp": "6"}, {"k": "u", "d": "&", "compactUp": "7"}, {"k": "i", "d": "*", "compactUp": "8"}, {"k": "o", "d": "(", "compactUp": "9"}, {"k": "p", "d": ")", "compactUp": "0"}, {"k": "/", "d": "?"}, {"k": "-", "d": "_"}, {"k": "'", "d": "\"", "compact": "Backspace"}]},
      {"keys": ["Shift", {"k": "Ctrl", "d": "Alt"}, {"k": "a", "d": ";"}, {"k": "s", "d": ":"}, {"k": "d", "d": "'"}, {"k": "f", "d": "\""}, {"k": "g", "d": "<"}, {"k": "h", "d": ">"}, {"k": "j", "d": "["}, {"k": "k", "d": "]"}, {"k": "l", "d": "\\"}, {"k": ".", "d": ","}, {"k": "Up", "d": "PageUp"}, {"k": "Enter", "w": 2}]},
      {"id": "bottom", "keys": ["Hide", "System", {"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, {"k": "Space", "w": 2}, {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"]}
    ]},
    "c19": {"columns": 19, "rows": [
      {"fullOnly": true, "keys": ["Esc", {"k": "`", "d": "~"}, "1", "2", "3", "4", "5", "6", "7", "8", "9", "0", "~", "@", "|", "&", "<", ">", "Shortcuts"]},
      {"keys": [{"k": "Tab", "compact": "Esc"}, {"k": "ShiftTab", "compact": {"k": "Tab", "d": "ShiftTab"}}, {"k": "q", "d": "!", "compactUp": "1"}, {"k": "w", "d": "@", "compactUp": "2"}, {"k": "e", "d": "#", "compactUp": "3"}, {"k": "r", "d": "$", "compactUp": "4"}, {"k": "t", "d": "%", "compactUp": "5"}, {"k": "y", "d": "^", "compactUp": "6"}, {"k": "u", "d": "&", "compactUp": "7"}, {"k": "i", "d": "*", "compactUp": "8"}, {"k": "o", "d": "(", "compactUp": "9"}, {"k": "p", "d": ")", "compactUp": "0"}, {"k": "[", "d": "{"}, {"k": "]", "d": "}"}, {"k": "\\", "d": "|"}, {"k": "-", "d": "_"}, {"k": "=", "d": "+"}, {"k": "Backspace", "w": 2}]},
      {"keys": ["Shift", "Ctrl", "Alt", {"k": "a", "d": ";"}, {"k": "s", "d": ":"}, {"k": "d", "d": "'"}, {"k": "f", "d": "\""}, {"k": "g", "d": "<"}, {"k": "h", "d": ">"}, {"k": "j", "d": "["}, {"k": "k", "d": "]"}, {"k": "l", "d": "\\"}, {"k": ";", "d": ":"}, {"k": "'", "d": "\""}, {"k": "Enter", "w": 2}, "Ctrl", {"k": "Up", "d": "PageUp"}, "NumberRow"]},
      {"id": "bottom", "keys": ["Hide", "System", {"k": "Space", "w": 2}, {"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, {"k": ",", "d": "<"}, {"k": ".", "d": ">"}, {"k": "/", "d": "?"}, {"k": "Space", "w": 2}, {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}]}
    ]}
  },
  "standardSets": {
    "jika-standard-terminal": {
      "layouts": [
        {"device": "iphone", "orientation": "vertical", "family": "c10"},
        {"device": "duo-outer", "orientation": "vertical", "family": "c12"},
        {"device": "duo-inner", "orientation": "vertical", "family": "c15"},
        {"device": "duo-outer", "orientation": "horizontal", "family": "c15"},
        {"device": "iphone", "orientation": "horizontal", "family": "c15"},
        {"device": "duo-inner", "orientation": "horizontal", "family": "c19"},
        {"device": "ipad", "orientation": "vertical", "family": "c15"},
        {"device": "ipad", "orientation": "horizontal", "family": "c19"}
      ]
    },
    "jika-standard-desktop": {
      "layouts": [
        {"device": "iphone", "orientation": "vertical", "family": "c10"},
        {"device": "duo-outer", "orientation": "vertical", "family": "c12"},
        {"device": "duo-inner", "orientation": "vertical", "family": "c15"},
        {"device": "duo-outer", "orientation": "horizontal", "family": "c15"},
        {"device": "iphone", "orientation": "horizontal", "family": "c15"},
        {"device": "duo-inner", "orientation": "horizontal", "family": "c19"},
        {"device": "ipad", "orientation": "vertical", "family": "c15"},
        {"device": "ipad", "orientation": "horizontal", "family": "c19"}
      ],
      "rowOverrides": {
        "c10": {"bottom": {"keys": ["Hide", "System", {"k": "Ctrl", "d": "Alt"}, "Command", "Space", "Shift", {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"], "compactKeys": ["Hide", "System", "Esc", {"k": "Tab", "d": "ShiftTab"}, "Command", "Space", {"k": "Ctrl", "d": "Alt"}, "Shift", "PagePad", "NumberRow"]}},
        "c12": {"bottom": {"keys": ["Hide", "System", {"k": "Ctrl", "d": "Alt"}, "Command", {"k": "Space", "w": 3}, {"k": "Ctrl", "d": "Alt"}, {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"]}},
        "c15": {"bottom": {"keys": ["Hide", "System", {"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, "Command", "Space", {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}, "NumberRow"]}},
        "c19": {"bottom": {"keys": ["Hide", "System", "Command", "Space", {"k": "z", "d": "`"}, {"k": "x", "d": "~"}, {"k": "c", "d": "="}, {"k": "v", "d": "+"}, {"k": "b", "d": "{"}, {"k": "n", "d": "}"}, {"k": "m", "d": "|"}, {"k": ",", "d": "<"}, {"k": ".", "d": ">"}, {"k": "/", "d": "?"}, {"k": "Space", "w": 2}, {"k": "Left", "d": "Home"}, {"k": "Down", "d": "PageDown"}, {"k": "Right", "d": "End"}]}}
      }
    }
  },
  "screens": [
    {"id": "iphone-portrait", "width": 402, "height": 874, "orientation": "portrait", "family": "c10", "keyH": 42, "gap": 5, "rowGap": 7, "blockGap": 0, "pad": {"top": 8, "side": 4, "bottom": 34}, "frame": "phone"},
    {"id": "duo-outer-portrait", "width": 466, "height": 678, "orientation": "portrait", "family": "c12", "keyH": 40, "gap": 5, "rowGap": 6, "blockGap": 0, "pad": {"top": 8, "side": 4, "bottom": 34}, "padProvisional": true, "frame": "phone duo-o"},
    {"id": "duo-inner-portrait", "width": 669, "height": 951, "orientation": "portrait", "family": "c15", "keyH": 44, "gap": 5, "rowGap": 5, "blockGap": 0, "pad": {"top": 8, "side": 10, "bottom": 24}, "padProvisional": true, "frame": "phone duo-i tall"},
    {"id": "duo-outer-landscape", "width": 678, "height": 466, "orientation": "landscape", "family": "c15", "keyH": 38, "gap": 4, "rowGap": 4, "blockGap": 0, "pad": {"top": 6, "side": 50, "bottom": 21}, "padProvisional": true, "frame": "phone duo-o land"},
    {"id": "iphone-landscape", "width": 874, "height": 402, "orientation": "landscape", "family": "c15", "keyH": 32, "gap": 4, "rowGap": 4, "blockGap": 0, "pad": {"top": 6, "side": 59, "bottom": 21}, "frame": "phone land"},
    {"id": "duo-inner-landscape", "width": 951, "height": 669, "orientation": "landscape", "family": "c19", "keyH": 44, "gap": 4, "rowGap": 6, "blockGap": 0, "pad": {"top": 8, "side": 14, "bottom": 21}, "padProvisional": true, "frame": "phone duo-i"},
    {"id": "ipad-portrait", "width": 834, "height": 1194, "orientation": "portrait", "family": "c15", "keyH": 44, "gap": 5, "rowGap": 5, "blockGap": 0, "pad": {"top": 8, "side": 10, "bottom": 20}, "frame": "phone tablet tall"},
    {"id": "ipad-landscape", "width": 1194, "height": 834, "orientation": "landscape", "family": "c19", "keyH": 44, "gap": 4, "rowGap": 6, "blockGap": 0, "pad": {"top": 8, "side": 14, "bottom": 20}, "frame": "phone tablet"}
  ]
};
