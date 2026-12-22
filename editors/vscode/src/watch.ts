import * as vscode from "vscode";
import * as path from "path";
import { Ctx } from "./ctx";
import { OLS_CONFIG_JSON_NAME, OLS_CONFIG_JSONC_NAME, parseOlsFile } from "./extension";
import { log } from "./util";

export function watchOlsConfigFile(ctx: Ctx, folder: string) {
    for (const name of [OLS_CONFIG_JSON_NAME, OLS_CONFIG_JSONC_NAME]) {
        const watcher = vscode.workspace.createFileSystemWatcher(path.join(folder, name));
        const reload = async (uri: vscode.Uri) => {
            log.info(`${name} modified - restarting client`);
            await parseOlsFile(ctx.config, folder);
            vscode.commands.executeCommand("ols.restart");
        };
        watcher.onDidCreate(reload);
        watcher.onDidChange(reload);
    }
}
