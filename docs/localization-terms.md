# Localization terms

Use these terms in `ramnotes/App/Localizable.xcstrings`. System terms follow macOS. App terms follow the [glossary](GLOSSARY.md).

The translations still need native-speaker review. Update this list before changing a term across the catalog.

## Fixed rules

- Keep `RAMnotes`, `iCloud`, `UTF-8`, `.txt`, `.md`, `esc`, and the modifier symbols ⌃ ⌥ ⇧ ⌘ unchanged.
- Keep `RAMnotes` in every translation whose English text has it. A translation may name `RAMnotes` more often than English does, for example as a sentence subject where the English uses the passive. `scripts/check-localizations.sh` rejects a missing or misspelled name.
- Keep `Finder` unchanged, except in Simplified Chinese, where Apple uses 访达.
- Keep `Dock` unchanged, except in Simplified Chinese, where Apple uses 程序坞.
- Keep the ellipsis `…` on menu items and buttons that open a panel. German puts a space before it, as Apple does (`Einstellungen …`).
- Use title case in menu titles only where the language uses it (English, Brazilian Portuguese menu items follow Apple's capitalization).

## System terms

### Trash

- en: Trash
- es: Papelera
- pt: Lixo
- de: Papierkorb
- fr: Corbeille
- ar: سلة المهملات
- ja: ゴミ箱
- zh-Hans: 废纸篓

### Move to Trash

- en: Move to Trash
- es: Trasladar a la Papelera
- pt: Mover para o Lixo
- de: In den Papierkorb legen
- fr: Placer dans la corbeille
- ar: نقل إلى سلة المهملات
- ja: ゴミ箱に入れる
- zh-Hans: 移到废纸篓

### Settings

- en: Settings
- es: Ajustes
- pt: Ajustes
- de: Einstellungen
- fr: Réglages
- ar: الإعدادات
- ja: 設定
- zh-Hans: 设置

### System Settings

- en: System Settings
- es: Ajustes del Sistema
- pt: Ajustes do Sistema
- de: Systemeinstellungen
- fr: Réglages Système
- ar: إعدادات النظام
- ja: システム設定
- zh-Hans: 系统设置

### General (pane)

- en: General
- es: General
- pt: Geral
- de: Allgemein
- fr: Général
- ar: عام
- ja: 一般
- zh-Hans: 通用

### Login Items & Extensions

- en: Login Items & Extensions
- es: Ítems de inicio y extensiones
- pt: Itens de Início e Extensões
- de: Anmeldeobjekte & Erweiterungen
- fr: Ouverture et extensions
- ar: عناصر تسجيل الدخول والامتدادات
- ja: ログイン項目と機能拡張
- zh-Hans: 登录项与扩展

### Finder

- en: Finder
- es: Finder
- pt: Finder
- de: Finder
- fr: Finder
- ar: Finder
- ja: Finder
- zh-Hans: 访达

### Show in Finder

- en: Show in Finder
- es: Mostrar en Finder
- pt: Mostrar no Finder
- de: Im Finder zeigen
- fr: Afficher dans le Finder
- ar: إظهار في Finder
- ja: Finderに表示
- zh-Hans: 在访达中显示

### Dock

- en: Dock
- es: Dock
- pt: Dock
- de: Dock
- fr: Dock
- ar: Dock
- ja: Dock
- zh-Hans: 程序坞

### menu bar

- en: menu bar
- es: barra de menús
- pt: barra de menus
- de: Menüleiste
- fr: barre des menus
- ar: شريط القائمة
- ja: メニューバー
- zh-Hans: 菜单栏

### About RAMnotes

- en: About RAMnotes
- es: Acerca de RAMnotes
- pt: Sobre o RAMnotes
- de: Über RAMnotes
- fr: À propos de RAMnotes
- ar: حول RAMnotes
- ja: RAMnotesについて
- zh-Hans: 关于RAMnotes

### Hide RAMnotes

- en: Hide RAMnotes
- es: Ocultar RAMnotes
- pt: Ocultar RAMnotes
- de: RAMnotes ausblenden
- fr: Masquer RAMnotes
- ar: إخفاء RAMnotes
- ja: RAMnotesを非表示
- zh-Hans: 隐藏RAMnotes

### Hide Others

- en: Hide Others
- es: Ocultar otros
- pt: Ocultar Outros
- de: Andere ausblenden
- fr: Masquer les autres
- ar: إخفاء الآخرين
- ja: ほかを非表示
- zh-Hans: 隐藏其他

### Show All

- en: Show All
- es: Mostrar todo
- pt: Mostrar Tudo
- de: Alle einblenden
- fr: Tout afficher
- ar: إظهار الكل
- ja: すべてを表示
- zh-Hans: 全部显示

### Quit RAMnotes

- en: Quit RAMnotes
- es: Salir de RAMnotes
- pt: Encerrar RAMnotes
- de: RAMnotes beenden
- fr: Quitter RAMnotes
- ar: إنهاء RAMnotes
- ja: RAMnotesを終了
- zh-Hans: 退出RAMnotes

### Services

- en: Services
- es: Servicios
- pt: Serviços
- de: Dienste
- fr: Services
- ar: الخدمات
- ja: サービス
- zh-Hans: 服务

### File (menu)

- en: File
- es: Archivo
- pt: Arquivo
- de: Ablage
- fr: Fichier
- ar: ملف
- ja: ファイル
- zh-Hans: 文件

### Edit (menu)

- en: Edit
- es: Edición
- pt: Editar
- de: Bearbeiten
- fr: Édition
- ar: تحرير
- ja: 編集
- zh-Hans: 编辑

### View (menu)

- en: View
- es: Visualización
- pt: Visualizar
- de: Darstellung
- fr: Présentation
- ar: عرض
- ja: 表示
- zh-Hans: 显示

### Window (menu)

- en: Window
- es: Ventana
- pt: Janela
- de: Fenster
- fr: Fenêtre
- ar: نافذة
- ja: ウインドウ
- zh-Hans: 窗口

### Help (menu)

- en: Help
- es: Ayuda
- pt: Ajuda
- de: Hilfe
- fr: Aide
- ar: مساعدة
- ja: ヘルプ
- zh-Hans: 帮助

### Undo

- en: Undo
- es: Deshacer
- pt: Desfazer
- de: Widerrufen
- fr: Annuler
- ar: تراجع
- ja: 取り消す
- zh-Hans: 撤销

### Redo

- en: Redo
- es: Rehacer
- pt: Refazer
- de: Wiederholen
- fr: Rétablir
- ar: إعادة
- ja: やり直す
- zh-Hans: 重做

### Cut

- en: Cut
- es: Cortar
- pt: Cortar
- de: Ausschneiden
- fr: Couper
- ar: قص
- ja: カット
- zh-Hans: 剪切

### Copy

- en: Copy
- es: Copiar
- pt: Copiar
- de: Kopieren
- fr: Copier
- ar: نسخ
- ja: コピー
- zh-Hans: 拷贝

### Paste

- en: Paste
- es: Pegar
- pt: Colar
- de: Einsetzen
- fr: Coller
- ar: لصق
- ja: ペースト
- zh-Hans: 粘贴

### Select All

- en: Select All
- es: Seleccionar todo
- pt: Selecionar Tudo
- de: Alles auswählen
- fr: Tout sélectionner
- ar: تحديد الكل
- ja: すべてを選択
- zh-Hans: 全选

### Find (menu)

- en: Find
- es: Buscar
- pt: Buscar
- de: Suchen
- fr: Rechercher
- ar: بحث
- ja: 検索
- zh-Hans: 查找

### Find Next

- en: Find Next
- es: Buscar siguiente
- pt: Buscar Próximo
- de: Weitersuchen
- fr: Rechercher le suivant
- ar: البحث عن التالي
- ja: 次を検索
- zh-Hans: 查找下一个

### Find Previous

- en: Find Previous
- es: Buscar anterior
- pt: Buscar Anterior
- de: Rückwärts suchen
- fr: Rechercher le précédent
- ar: البحث عن السابق
- ja: 前を検索
- zh-Hans: 查找上一个

### Use Selection for Find

- en: Use Selection for Find
- es: Usar selección para buscar
- pt: Usar Seleção para Buscar
- de: Auswahl für Suche verwenden
- fr: Utiliser la sélection pour la recherche
- ar: استخدام التحديد للبحث
- ja: 選択部分を検索に使用
- zh-Hans: 使用所选内容查找

### Open Link

- en: Open Link
- es: Abrir enlace
- pt: Abrir Link
- de: Link öffnen
- fr: Ouvrir le lien
- ar: فتح الرابط
- ja: リンクを開く
- zh-Hans: 打开链接

### Close

- en: Close
- es: Cerrar
- pt: Fechar
- de: Schließen
- fr: Fermer
- ar: إغلاق
- ja: 閉じる
- zh-Hans: 关闭

### Cancel

- en: Cancel
- es: Cancelar
- pt: Cancelar
- de: Abbrechen
- fr: Annuler
- ar: إلغاء
- ja: キャンセル
- zh-Hans: 取消

### OK

- en: OK
- es: OK
- pt: OK
- de: OK
- fr: OK
- ar: حسنًا
- ja: OK
- zh-Hans: 好

### Writing Tools

- en: Writing Tools
- es: Herramientas de escritura
- pt: Ferramentas de Escrita
- de: Schreibtools
- fr: Outils d’écriture
- ar: أدوات الكتابة
- ja: 作文ツール
- zh-Hans: 写作工具

### keyboard shortcut

- en: keyboard shortcut
- es: función rápida
- pt: atalho
- de: Tastaturkurzbefehl
- fr: raccourci
- ar: اختصار
- ja: ショートカット
- zh-Hans: 快捷键

### Space (key)

- en: Space
- es: Espacio
- pt: Espaço
- de: Leertaste
- fr: Espace
- ar: مسافة
- ja: スペース
- zh-Hans: 空格

### pt (points)

- en: pt
- es: pt
- pt: pt
- de: pt
- fr: pt
- ar: نقطة
- ja: pt
- zh-Hans: 磅

### Light / Dark

- en: Light / Dark
- es: Claro / Oscuro
- pt: Claro / Escuro
- de: Hell / Dunkel
- fr: Clair / Sombre
- ar: فاتح / داكن
- ja: ライト / ダーク
- zh-Hans: 浅色 / 深色

### Regular / Medium / Semibold / Bold

- en: Regular / Medium / Semibold / Bold
- es: Normal / Medio / Seminegrita / Negrita
- pt: Regular / Médio / Seminegrito / Negrito
- de: Normal / Mittel / Halbfett / Fett
- fr: Normal / Moyen / Semi-gras / Gras
- ar: عادي / متوسط / شبه عريض / عريض
- ja: レギュラー / ミディアム / セミボールド / ボールド
- zh-Hans: 常规体 / 中等 / 中粗体 / 粗体

## App terms

### note

- en: note
- es: nota
- pt: nota
- de: Notiz
- fr: note
- ar: ملاحظة
- ja: メモ
- zh-Hans: 笔记

### note window

- en: note window
- es: ventana de nota
- pt: janela da nota
- de: Notizfenster
- fr: fenêtre de note
- ar: نافذة الملاحظة
- ja: メモウインドウ
- zh-Hans: 笔记窗口

### note list

- en: note list
- es: lista de notas
- pt: lista de notas
- de: Notizliste
- fr: liste des notes
- ar: قائمة الملاحظات
- ja: メモリスト
- zh-Hans: 笔记列表

### note group (open notes shown together)

- en: note group
- es: grupo de notas
- pt: grupo de notas
- de: Notizgruppe
- fr: groupe de notes
- ar: مجموعة الملاحظات
- ja: メモグループ
- zh-Hans: 笔记组

### Toggle Notes

- en: Toggle Notes
- es: Mostrar u ocultar notas
- pt: Mostrar/Ocultar Notas
- de: Notizen ein-/ausblenden
- fr: Afficher/masquer les notes
- ar: إظهار/إخفاء الملاحظات
- ja: メモの表示/非表示
- zh-Hans: 显示/隐藏笔记

### Toggle note list

- en: Toggle note list
- es: Mostrar u ocultar la lista de notas
- pt: Mostrar ou ocultar a lista de notas
- de: Notizliste ein- oder ausblenden
- fr: Afficher ou masquer la liste des notes
- ar: إظهار أو إخفاء قائمة الملاحظات
- ja: メモリストの表示を切り替える
- zh-Hans: 显示或隐藏笔记列表

### default notes folder

- en: default notes folder
- es: carpeta de notas predeterminada
- pt: pasta de notas padrão
- de: Standardordner für Notizen
- fr: dossier de notes par défaut
- ar: مجلد الملاحظات الافتراضي
- ja: デフォルトのメモフォルダ
- zh-Hans: 默认笔记文件夹

### custom path

- en: custom path
- es: ruta personalizada
- pt: caminho personalizado
- de: eigener Pfad
- fr: chemin personnalisé
- ar: مسار مخصص
- ja: カスタムパス
- zh-Hans: 自定义路径

### collection

- en: collection
- es: colección
- pt: coleção
- de: Sammlung
- fr: collection
- ar: المجموعة
- ja: コレクション
- zh-Hans: 集合

### recovery note

- en: recovery note
- es: nota de recuperación
- pt: nota de recuperação
- de: Wiederherstellungsnotiz
- fr: note de récupération
- ar: ملاحظة الاسترداد
- ja: 復旧メモ
- zh-Hans: 恢复笔记

### recovery journal

- en: recovery journal
- es: registro de recuperación
- pt: registro de recuperação
- de: Wiederherstellungsprotokoll
- fr: journal de récupération
- ar: سجل الاسترداد
- ja: 復旧ジャーナル
- zh-Hans: 恢复日志

### recovery copy

- en: recovery copy
- es: copia de recuperación
- pt: cópia de recuperação
- de: Wiederherstellungskopie
- fr: copie de récupération
- ar: نسخة الاسترداد
- ja: 復旧コピー
- zh-Hans: 恢复副本

### preserved text

- en: preserved text
- es: texto conservado
- pt: texto preservado
- de: aufbewahrter Text
- fr: texte conservé
- ar: النص المحفوظ
- ja: 保持されたテキスト
- zh-Hans: 保留的文本

### background tint

- en: background tint
- es: tono de fondo
- pt: tonalidade do fundo
- de: Hintergrundtönung
- fr: teinte d’arrière-plan
- ar: لون الخلفية
- ja: 背景の色合い
- zh-Hans: 背景色调

### location operation

- en: location operation
- es: operación de ubicación
- pt: mudança de local
- de: Speicherortvorgang
- fr: opération d’emplacement
- ar: عملية الموقع
- ja: 場所の操作
- zh-Hans: 位置更改

### relink / Locate File…

- en: Locate File…
- es: Localizar archivo…
- pt: Localizar Arquivo…
- de: Datei suchen …
- fr: Localiser le fichier…
- ar: تحديد موقع الملف…
- ja: ファイルを探す…
- zh-Hans: 定位文件…

### Move To…

- en: Move To…
- es: Trasladar a…
- pt: Mover Para…
- de: Bewegen nach …
- fr: Déplacer vers…
- ar: نقل إلى…
- ja: 移動…
- zh-Hans: 移动到…

### Save a Copy…

- en: Save a Copy…
- es: Guardar una copia…
- pt: Salvar uma Cópia…
- de: Kopie sichern …
- fr: Enregistrer une copie…
- ar: حفظ نسخة…
- ja: コピーを保存…
- zh-Hans: 存储副本…

### Add Existing Files…

- en: Add Existing Files…
- es: Añadir archivos existentes…
- pt: Adicionar Arquivos Existentes…
- de: Vorhandene Dateien hinzufügen …
- fr: Ajouter des fichiers existants…
- ar: إضافة ملفات موجودة…
- ja: 既存のファイルを追加…
- zh-Hans: 添加现有文件…

### Commands

- en: Commands
- es: Comandos
- pt: Comandos
- de: Befehle
- fr: Commandes
- ar: الأوامر
- ja: コマンド
- zh-Hans: 命令

### global shortcut

- en: global shortcut
- es: función rápida global
- pt: atalho global
- de: globaler Kurzbefehl
- fr: raccourci global
- ar: اختصار عام
- ja: グローバルショートカット
- zh-Hans: 全局快捷键

### menu-bar scroll gesture

- en: menu-bar scroll gesture
- es: gesto de desplazamiento en la barra de menús
- pt: gesto de rolagem na barra de menus
- de: Scrollgeste in der Menüleiste
- fr: geste de défilement dans la barre des menus
- ar: إيماءة التمرير في شريط القائمة
- ja: メニューバーのスクロールジェスチャ
- zh-Hans: 菜单栏滚动手势
