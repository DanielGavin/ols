import * as vscode from "vscode";
import * as path from "path";
import { Ctx } from "./ctx";
import { OLS_CONFIG_JSON_NAME, OLS_CONFIG_JSONC_NAME, parseOlsFiles } from "./extension";
import { log } from "./util";

export function watchOlsConfigFile(ctx: Ctx, folders: string[]) {
    for (const folder of new Set(folders)) {
        for (const name of [OLS_CONFIG_JSON_NAME, OLS_CONFIG_JSONC_NAME]) {
            const watcher = vscode.workspace.createFileSystemWatcher(path.join(folder, name));
            const reload = async () => {
                log.info(`${name} modified - restarting client`);
                await parseOlsFiles(ctx.config, folders);
                vscode.commands.executeCommand("ols.restart");
            };
            watcher.onDidCreate(reload);
            watcher.onDidChange(reload);
        }
    }
}
