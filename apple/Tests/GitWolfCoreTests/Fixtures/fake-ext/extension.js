const vscode = require('vscode');

exports.activate = async function (context) {
  const out = vscode.window.createOutputChannel('Fixture');
  out.appendLine('activated with level ' + vscode.workspace.getConfiguration('fixture').get('level'));

  const diagnostics = vscode.languages.createDiagnosticCollection('fixture');
  const check = doc => {
    if (doc.languageId !== 'fixture') return;
    const found = [];
    for (let i = 0; i < doc.lineCount; i++) {
      const col = doc.lineAt(i).text.indexOf('TODO');
      if (col >= 0) {
        const d = new vscode.Diagnostic(new vscode.Range(i, col, i, col + 4), 'Found a TODO', vscode.DiagnosticSeverity.Warning);
        d.source = 'fixture'; d.code = 'todo';
        found.push(d);
      }
    }
    diagnostics.set(doc.uri, found);
  };
  vscode.workspace.textDocuments.forEach(check);
  context.subscriptions.push(vscode.workspace.onDidOpenTextDocument(check), vscode.workspace.onDidChangeTextDocument(e => check(e.document)));

  context.subscriptions.push(vscode.commands.registerCommand('fixture.hello', name => {
    vscode.window.showInformationMessage('Hello ' + name);
    return 'hi ' + name;
  }));

  vscode.languages.registerCompletionItemProvider('fixture', {
    provideCompletionItems() {
      const snippet = new vscode.CompletionItem('beta', vscode.CompletionItemKind.Snippet);
      snippet.insertText = new vscode.SnippetString('beta(${1:x})');
      return [new vscode.CompletionItem('alpha', vscode.CompletionItemKind.Keyword), snippet];
    },
  }, '.');
  vscode.languages.registerHoverProvider('fixture', {
    provideHover(doc, pos) {
      const range = doc.getWordRangeAtPosition(pos);
      return range ? new vscode.Hover(new vscode.MarkdownString('**' + doc.getText(range) + '**'), range) : undefined;
    },
  });
  vscode.languages.registerDefinitionProvider('fixture', {
    provideDefinition(doc) { return new vscode.Location(doc.uri, new vscode.Range(0, 0, 0, 3)); },
  });
  vscode.languages.registerDocumentFormattingEditProvider('fixture', {
    provideDocumentFormattingEdits(doc) {
      const edits = [];
      for (let i = 0; i < doc.lineCount; i++) {
        const line = doc.lineAt(i);
        const trimmed = line.text.replace(/\s+$/, '');
        if (trimmed.length !== line.text.length) edits.push(vscode.TextEdit.delete(new vscode.Range(i, trimmed.length, i, line.text.length)));
      }
      return edits;
    },
  });

  const item = vscode.window.createStatusBarItem(vscode.StatusBarAlignment.Right, 10);
  item.text = 'fixture ready';
  item.command = 'fixture.hello';
  item.show();

  // Not supported: must be recorded, must not throw.
  await vscode.window.showQuickPick(['a', 'b']);
  vscode.window.createTreeView('x', {});
  await vscode.commands.executeCommand('editor.action.unknownBuiltin');
};
