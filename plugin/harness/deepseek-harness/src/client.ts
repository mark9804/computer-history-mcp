window.__ModuleLoader__.load({
  id: 'dsh-computer-history-harness',
  factory(require) {
    type ReactModule = typeof import('react');
    type ReactNode = import('react').ReactNode;
    type FormEvent = import('react').FormEvent<HTMLFormElement>;
    type ChangeEvent<T extends HTMLElement> = import('react').ChangeEvent<T>;

    const React = require('react') as ReactModule;
    const h = React.createElement;
    const { useCallback, useEffect, useId, useRef, useState } = React;

    const NS = 'computerHistory';
    const API = '/computer-history/settings';

    const zh = {
      nav: '计算机使用历史',
      title: '计算机使用历史',
      description:
        '选择 DSH 调用 computer-history 的方式并配置 MCP 连接。令牌只保存在 DSH 凭据中，不会写入插件配置或仓库。',
      connectionLabel: '连接状态',
      stateUnknown: '未知状态',
      stateConnected: '已连接',
      stateConnecting: '正在连接…',
      stateReconnecting: '正在重连…',
      stateWaitingCredentials: '等待令牌',
      stateWaitingAuthorization: '等待授权',
      stateFailed: '连接失败',
      stateClosed: '已断开',
      stateDisabled: '未启用',
      stateMissing: '尚未注册',
      toolUnit: '个工具',
      refresh: '刷新状态',
      refreshing: '正在刷新…',
      modeLabel: '调用方式',
      modeHttp: 'HTTP',
      modeStdio: 'stdio',
      modeAdvanced: '高级',
      advancedHint:
        '从 computer-history 的 WebUI 复制任意一种 MCP 配置（HTTP 或 stdio）并粘贴到这里。保存时会自动解析调用方式、地址和令牌。',
      advancedLabel: 'MCP 配置 JSON',
      advancedPlaceholder:
        '{\n  "mcpServers": {\n    "computer-history": {\n      "url": "http://127.0.0.1:43180/mcp",\n      "headers": {\n        "Authorization": "Bearer chmcp_…"\n      }\n    }\n  }\n}',
      urlLabelHttp: 'MCP 端点 URL',
      urlLabelStdio: 'COMPUTER_HISTORY_URL',
      urlHint:
        '只允许本机地址：HTTP 模式可用 localhost、127.0.0.0/8 或 [::1]；stdio 模式仅支持 http://127.0.0.1、http://localhost 或 http://[::1]。默认端点是 http://127.0.0.1:43180/mcp。',
      commandLabel: 'Node 可执行文件',
      commandHint:
        '运行 computer-history-mcp stdio 的命令。默认指向已安装的 ComputerHistoryHost.app。',
      argsLabel: '启动参数',
      argsHint: '每行一个参数，保持顺序。默认是 CLI 脚本路径和 stdio。',
      tokenLabel: '客户端令牌',
      tokenConfigured: '已配置令牌；留空保持不变。',
      tokenMissing: '尚未配置令牌；请填写一个 chmcp_… 客户端令牌。',
      tokenHint: '令牌通过 DSH credentials 保存。',
      tokenAdvancedHint:
        '粘贴的配置中如果带有令牌，会优先使用；否则使用这里填写的或已保存的令牌。',
      tokenPlaceholderConfigured: '••••••••（已配置）',
      tokenPlaceholderEmpty: 'chmcp_…',
      save: '保存并连接',
      saving: '正在保存…',
      loading: '正在读取设置…',
      loadErrorTitle: '无法读取设置',
      loadError: '无法读取计算机使用历史的设置。请确认已登录并重试。',
      retry: '重试',
      saved: '已保存，正在刷新连接状态。',
      statusHint:
        '工具权限由客户端令牌的 scope 决定；配置保存后会重新连接 MCP 服务。',
      errorOwner: '只有当前 DSH 所有者可以修改这些设置。',
      errorBody: '请求无效，请重试。',
      errorInvalidJson: '粘贴的内容不是有效的 JSON。',
      errorMcpServerMissing: '没有找到 mcpServers 里的 computer-history 配置。',
      errorUnsupportedShape: '无法识别这段 MCP 配置的结构。',
      errorMixedTransport: '同一项配置里同时出现了 url 和 command，无法判断调用方式。',
      errorMissingTransport: '配置里需要包含 url（HTTP）或 command（stdio）。',
      errorInvalidUrl:
        '服务地址无效：HTTP 模式必须是本机 http(s) URL（localhost、127.0.0.0/8 或 [::1]）；stdio 模式仅支持 http://127.0.0.1、http://localhost 或 http://[::1]；且不能包含内嵌凭据或 ${...} 模板。',
      errorInvalidCommand:
        'stdio 命令无效；不能包含 NUL 或 ${...} 模板（不会检查文件是否可执行）。',
      errorMissingCommand: 'stdio 模式需要填写 Node 可执行文件。',
      errorInvalidArgs: '启动参数无效；每行一个参数，且不能包含 ${...} 模板。',
      errorInvalidEnv:
        '环境变量配置无效：变量名需以字母或下划线开头，仅含字母、数字、下划线，且值不能包含 ${...} 模板。',
      errorInvalidHeaders:
        '请求头配置无效：名称需为合法 HTTP 头名称，值不能包含控制字符（HTAB 除外）或 ${...} 模板。',
      errorReservedEnv:
        '额外的环境变量不能使用插件保留的 COMPUTER_HISTORY_TOKEN / COMPUTER_HISTORY_URL；粘贴配置中的这些键会被提取为令牌或地址，不会作为普通环境变量保存。',
      errorReservedHeader:
        '额外的请求头不能包含 Authorization；粘贴配置中的 Authorization 会被提取为客户端令牌。',
      errorInvalidToken:
        '客户端令牌无效；必须是 1–4096 个可打印 ASCII 字符，不含空白、控制字符或 ${...} 模板。粘贴 Authorization 时必须使用 Bearer 方案。',
      errorMissingToken: '请填写客户端令牌，或在粘贴的配置中提供令牌。',
      errorInvalidMode: '请选择调用方式。',
      errorInvalidConfig: '插件配置无效；请检查连接字段后重试。',
      errorCredentialUnavailable: '无法读取 DSH 凭据存储，设置未改动。请稍后重试。',
      errorCredentialNotWritable: 'DSH 凭据存储不可写，设置未改动。',
      errorConfigNotEditable: '当前 profile 无法编辑该插件配置，设置未改动。',
      errorConfigSavedTokenFailed:
        '配置已改变，但新令牌保存失败；请检查设置并重新保存令牌。',
      errorUnauthenticated: 'DSH 登录状态已失效，请重新登录后再试。',
      errorForbiddenTransport: 'DSH 拒绝了这个请求（来源或认证校验失败）。',
      errorServiceUnavailable: 'DSH 服务暂时不可用，请稍后重试。',
      errorSaveFailed: '保存失败，请稍后重试或查看 DSH 日志。',
      errorGeneric: '操作失败，请重试。',
    } as const;

    type LocaleKey = keyof typeof zh;
    type LocaleDict = Record<LocaleKey, string>;
    type Translate = (key: LocaleKey) => string;

    const en: LocaleDict = {
      nav: 'Computer History',
      title: 'Computer History',
      description:
        'Choose how DSH calls computer-history and configure the MCP connection. Tokens are stored only in DSH credentials and are never written to plugin config or the repository.',
      connectionLabel: 'Connection',
      stateUnknown: 'Unknown state',
      stateConnected: 'Connected',
      stateConnecting: 'Connecting…',
      stateReconnecting: 'Reconnecting…',
      stateWaitingCredentials: 'Waiting for a token',
      stateWaitingAuthorization: 'Waiting for authorization',
      stateFailed: 'Connection failed',
      stateClosed: 'Disconnected',
      stateDisabled: 'Disabled',
      stateMissing: 'Not registered',
      toolUnit: 'tools',
      refresh: 'Refresh status',
      refreshing: 'Refreshing…',
      modeLabel: 'Connection method',
      modeHttp: 'HTTP',
      modeStdio: 'stdio',
      modeAdvanced: 'Advanced',
      advancedHint:
        'Paste an MCP config copied from the computer-history WebUI (HTTP or stdio). Saving parses the call mode, address, and token.',
      advancedLabel: 'MCP config JSON',
      advancedPlaceholder:
        '{\n  "mcpServers": {\n    "computer-history": {\n      "url": "http://127.0.0.1:43180/mcp",\n      "headers": {\n        "Authorization": "Bearer chmcp_…"\n      }\n    }\n  }\n}',
      urlLabelHttp: 'MCP endpoint URL',
      urlLabelStdio: 'COMPUTER_HISTORY_URL',
      urlHint:
        'Only local addresses are allowed: HTTP mode accepts localhost, 127.0.0.0/8, or [::1]; stdio mode accepts only http://127.0.0.1, http://localhost, or http://[::1]. The default endpoint is http://127.0.0.1:43180/mcp.',
      commandLabel: 'Node executable',
      commandHint:
        'The command that starts the computer-history-mcp stdio bridge. The default points at the installed ComputerHistoryHost.app.',
      argsLabel: 'Arguments',
      argsHint: 'One argument per line, in order. The default is the CLI script followed by stdio.',
      tokenLabel: 'Client token',
      tokenConfigured: 'A token is configured; leave this blank to keep it.',
      tokenMissing: 'No token is configured; enter a chmcp_… client token.',
      tokenHint: 'The token is stored in DSH credentials.',
      tokenAdvancedHint:
        'A token inside the pasted config takes precedence. Otherwise this field, or the stored token, is used.',
      tokenPlaceholderConfigured: '•••••••• (configured)',
      tokenPlaceholderEmpty: 'chmcp_…',
      save: 'Save and connect',
      saving: 'Saving…',
      loading: 'Reading settings…',
      loadErrorTitle: 'Could not read settings',
      loadError:
        'Could not read the Computer History settings. Confirm that you are signed in and try again.',
      retry: 'Retry',
      saved: 'Saved. Refreshing connection status.',
      statusHint:
        'The client token scopes decide which tools the agent can use. The MCP server reconnects after settings are saved.',
      errorOwner: 'Only the owner of this DSH Host can change these settings.',
      errorBody: 'The request was invalid. Try again.',
      errorInvalidJson: 'The pasted content is not valid JSON.',
      errorMcpServerMissing: 'No computer-history entry was found in mcpServers.',
      errorUnsupportedShape: 'The pasted MCP config has an unsupported shape.',
      errorMixedTransport:
        'The config contains both url and command, so the connection method is ambiguous.',
      errorMissingTransport: 'The config needs a url (HTTP) or a command (stdio).',
      errorInvalidUrl:
        'The service address must be a local http(s) URL (localhost, 127.0.0.0/8, or [::1]) in HTTP mode, or http://127.0.0.1, http://localhost, or http://[::1] in stdio mode; it must not contain embedded credentials or ${...} templates.',
      errorInvalidCommand:
        'The stdio command is invalid; it must not contain NUL or ${...} templates (the file is not checked for executability).',
      errorMissingCommand: 'stdio mode needs a Node executable.',
      errorInvalidArgs:
        'The arguments are invalid; use one argument per line and no ${...} templates.',
      errorInvalidEnv:
        'The environment configuration is invalid: names must start with a letter or underscore and contain only letters, digits, and underscores; values must not contain ${...} templates.',
      errorInvalidHeaders:
        'The headers configuration is invalid: names must be valid HTTP header names, and values must not contain control characters (except HTAB) or ${...} templates.',
      errorReservedEnv:
        'Extra environment entries cannot use the plugin-reserved COMPUTER_HISTORY_TOKEN or COMPUTER_HISTORY_URL names; pasted values for those keys are consumed as the token or URL and are not stored as ordinary environment variables.',
      errorReservedHeader:
        'Extra headers cannot include Authorization; a pasted Authorization header is consumed as the client token.',
      errorInvalidToken:
        'The client token is invalid; it must be 1-4096 printable ASCII characters with no whitespace, control characters, or ${...} templates. A pasted Authorization value must use the Bearer scheme.',
      errorMissingToken: 'Enter a client token or include one in the pasted config.',
      errorInvalidMode: 'Choose a connection method.',
      errorInvalidConfig: 'The plugin configuration is invalid; check the connection fields and try again.',
      errorCredentialUnavailable:
        'Could not read the DSH credential store; nothing was changed. Try again later.',
      errorCredentialNotWritable: 'The DSH credential store is not writable; nothing was changed.',
      errorConfigNotEditable:
        'This plugin config row cannot be edited in the active profile; nothing was changed.',
      errorConfigSavedTokenFailed:
        'The configuration changed, but the new token could not be stored. Check the settings and save the token again.',
      errorUnauthenticated: 'Your DSH session is no longer authenticated. Sign in again and retry.',
      errorForbiddenTransport: 'DSH rejected this request (origin or authentication check failed).',
      errorServiceUnavailable: 'The DSH service is temporarily unavailable. Try again later.',
      errorSaveFailed: 'Could not save. Try again or check the DSH log.',
      errorGeneric: 'The operation failed. Try again.',
    };

    const ERROR_KEYS: Record<string, LocaleKey> = {
      forbidden: 'errorOwner',
      invalid_body: 'errorBody',
      invalid_json: 'errorInvalidJson',
      mcp_server_missing: 'errorMcpServerMissing',
      unsupported_shape: 'errorUnsupportedShape',
      mixed_transport: 'errorMixedTransport',
      missing_transport: 'errorMissingTransport',
      invalid_url: 'errorInvalidUrl',
      invalid_command: 'errorInvalidCommand',
      missing_command: 'errorMissingCommand',
      invalid_args: 'errorInvalidArgs',
      invalid_env: 'errorInvalidEnv',
      invalid_headers: 'errorInvalidHeaders',
      invalid_token: 'errorInvalidToken',
      missing_token: 'errorMissingToken',
      invalid_mode: 'errorInvalidMode',
      invalid_config: 'errorInvalidConfig',
      reserved_env: 'errorReservedEnv',
      reserved_header: 'errorReservedHeader',
      credential_unavailable: 'errorCredentialUnavailable',
      credential_not_writable: 'errorCredentialNotWritable',
      config_not_editable: 'errorConfigNotEditable',
      config_saved_token_failed: 'errorConfigSavedTokenFailed',
      unauthenticated: 'errorUnauthenticated',
      forbidden_transport: 'errorForbiddenTransport',
      service_unavailable: 'errorServiceUnavailable',
      method_not_allowed: 'errorGeneric',
      save_failed: 'errorSaveFailed',
    };

    const STATE_KEYS: Record<string, LocaleKey> = {
      connected: 'stateConnected',
      connecting: 'stateConnecting',
      reconnecting: 'stateReconnecting',
      'waiting-credentials': 'stateWaitingCredentials',
      'waiting-authorization': 'stateWaitingAuthorization',
      failed: 'stateFailed',
      closed: 'stateClosed',
      disabled: 'stateDisabled',
      missing: 'stateMissing',
    };

    type ConnectionMode = 'http' | 'stdio';
    type SettingsMode = ConnectionMode | 'advanced';
    const TABS: ReadonlyArray<readonly [SettingsMode, LocaleKey]> = [
      ['http', 'modeHttp'],
      ['stdio', 'modeStdio'],
      ['advanced', 'modeAdvanced'],
    ];

    interface PublicConfig {
      readonly mode: ConnectionMode;
      readonly url: string;
      readonly command: string;
      readonly args: string[];
    }

    interface ConnectionView {
      readonly state: string;
      readonly toolCount?: number;
      readonly message?: string;
    }

    interface SettingsResponse {
      readonly ok: true;
      readonly config?: PublicConfig;
      readonly tokenConfigured?: boolean;
      readonly tokenSaved?: boolean;
      readonly configChanged?: boolean;
      readonly connection?: ConnectionView;
    }

    interface UiError {
      readonly code?: string;
      readonly message?: string;
    }

    type SaveRequest =
      | { readonly mode: 'advanced'; readonly rawConfig: string; readonly token?: string }
      | {
          readonly mode: 'stdio';
          readonly url: string;
          readonly command: string;
          readonly args: string[];
          readonly token?: string;
        }
      | { readonly mode: 'http'; readonly url: string; readonly token?: string };

    interface ClientLocaleService {
      register(namespace: string, dictionaries: { readonly zh: LocaleDict; readonly en: LocaleDict }): () => void;
      bind(namespace: string): Translate;
    }

    interface SlotOptions {
      readonly name: 'settings.section';
      readonly id: string;
      readonly order: number;
      readonly label: () => string;
      readonly locale: string;
    }

    interface ClientSlotsService {
      inject(name: string, callback: () => (() => void) | void): () => void;
      register(options: SlotOptions, component: () => ReactNode): () => void;
    }

    interface ClientContext {
      readonly locale: ClientLocaleService;
      readonly slots: ClientSlotsService;
      effect(callback: () => (() => void) | void, label?: string): () => void;
    }

    interface ClientPlugin {
      readonly inject: readonly string[];
      apply(ctx: ClientContext): void;
    }

    const CSS = `
.ch-settings { display:flex; flex-direction:column; gap:14px; padding:4px 2px 24px; max-width:760px; color:var(--dsw-alias-label-primary); font-size:13px; line-height:1.5; }
.ch-settings *, .ch-settings *::before, .ch-settings *::after { box-sizing:border-box; }
.ch-settings h2 { margin:0; font-size:20px; line-height:1.35; font-weight:600; letter-spacing:-.01em; }
.ch-lead { margin:6px 0 0; color:var(--dsw-alias-label-secondary); font-size:13px; line-height:1.65; }
.ch-card { display:flex; flex-direction:column; gap:14px; padding:14px 16px; border:.5px solid var(--dsw-alias-border-l1); border-radius:12px; background:var(--dsw-alias-bg-layer-1); }
.ch-statusbar { display:flex; align-items:center; justify-content:space-between; gap:12px; flex-wrap:wrap; }
.ch-status { display:flex; align-items:center; gap:8px; min-width:0; }
.ch-status-text { color:var(--dsw-alias-label-primary); }
.ch-dot { width:8px; height:8px; flex:none; border-radius:50%; background:var(--dsw-alias-state-idle-primary); }
.ch-dot[data-state="connected"] { background:var(--dsw-alias-state-success-primary); }
.ch-dot[data-state="connecting"], .ch-dot[data-state="reconnecting"] { background:var(--dsw-alias-state-warn-primary); }
.ch-dot[data-state="failed"] { background:var(--dsw-alias-state-error-primary); }
.ch-connection-message { margin:0; color:var(--dsw-alias-label-secondary); font-size:12px; line-height:1.55; overflow-wrap:anywhere; }
.ch-connection-message[data-error="true"] { color:var(--dsw-alias-state-error-primary); }
.ch-form { display:flex; flex-direction:column; gap:14px; }
.ch-fieldset { margin:0; padding:0; border:0; min-width:0; }
.ch-label { display:block; margin:0 0 6px; padding:0; color:var(--dsw-alias-label-primary); font-size:13px; font-weight:500; line-height:1.5; }
.ch-modes { display:inline-flex; flex-wrap:wrap; gap:2px; max-width:100%; padding:3px; border:.5px solid var(--dsw-alias-border-l1); border-radius:9px; background:var(--dsw-alias-bg-layer-2); }
.ch-mode { appearance:none; border:0; border-radius:6px; padding:5px 14px; font:inherit; font-size:13px; line-height:1.5; color:var(--dsw-alias-label-secondary); background:transparent; cursor:pointer; }
.ch-mode[aria-pressed="true"] { color:var(--dsw-alias-label-primary); font-weight:500; background:var(--dsw-alias-bg-layer-1); box-shadow:0 0 0 .5px var(--dsw-alias-border-l2); }
.ch-field { display:flex; flex-direction:column; gap:6px; }
.ch-input, .ch-textarea { width:100%; min-width:0; border:.5px solid var(--dsw-alias-border-l4); border-radius:var(--dsw-radius-md); background:var(--dsw-alias-bg-layer-3); color:var(--dsw-alias-label-primary); font:inherit; font-size:13px; line-height:1.5; padding:6px 10px; }
.ch-input { height:34px; }
.ch-textarea { min-height:156px; resize:vertical; font-family:var(--dsw-font-family-mono, ui-monospace, SFMono-Regular, Menlo, monospace); font-size:12px; line-height:1.65; tab-size:2; }
.ch-input::placeholder, .ch-textarea::placeholder { color:var(--dsw-alias-label-tertiary); }
.ch-input:focus-visible, .ch-textarea:focus-visible { outline:none; border-color:var(--dsw-alias-state-business-primary); }
.ch-input:disabled, .ch-textarea:disabled { opacity:.55; cursor:default; }
.ch-hint { margin:0; color:var(--dsw-alias-label-tertiary); font-size:12px; line-height:1.55; }
.ch-actions { display:flex; align-items:center; gap:10px; flex-wrap:wrap; }
.ch-actions .ch-hint { flex:1; min-width:180px; }
.ch-primary { appearance:none; border:1px solid transparent; border-radius:var(--dsw-radius-md); padding:5px 14px; font:inherit; font-size:13px; line-height:1.5; cursor:pointer; background:var(--dsw-alias-label-primary); color:var(--dsw-alias-bg-layer-3); }
.ch-secondary { appearance:none; border:.5px solid var(--dsw-alias-border-l2); border-radius:var(--dsw-radius-md); padding:4px 10px; font:inherit; font-size:12px; line-height:1.5; cursor:pointer; background:transparent; color:var(--dsw-alias-label-secondary); }
.ch-primary:disabled, .ch-secondary:disabled, .ch-mode:disabled { opacity:.4; cursor:default; }
.ch-primary:focus-visible, .ch-secondary:focus-visible, .ch-mode:focus-visible { outline:var(--dsw-focus-ring-width, 2px) solid var(--dsw-focus-ring-color, var(--dsw-alias-state-business-primary)); outline-offset:1px; }
.ch-alert { margin:0; padding:10px 12px; border:.5px solid transparent; border-radius:9px; font-size:12px; line-height:1.55; }
.ch-alert-error { border-color:var(--dsw-alias-state-error-primary); color:var(--dsw-alias-state-error-primary); }
.ch-alert-ok { border-color:var(--dsw-alias-state-success-primary); color:var(--dsw-alias-state-success-primary); }
.ch-loading, .ch-empty { margin:0; color:var(--dsw-alias-label-secondary); font-size:13px; line-height:1.6; }
@media (max-width: 640px) {
  .ch-card { padding:12px; }
  .ch-primary { width:100%; }
}
`;

    function isRecord(value: unknown): value is Record<string, unknown> {
      return value !== null && typeof value === 'object' && !Array.isArray(value);
    }

    function toUiError(error: unknown): UiError {
      if (isRecord(error)) {
        return {
          ...(typeof error.code === 'string' ? { code: error.code } : {}),
          ...(typeof error.message === 'string' ? { message: error.message } : {}),
        };
      }
      return { message: String(error) };
    }

    function splitArgs(text: string): string[] {
      return text
        .split(/\r?\n/)
        .map((line) => line.trim())
        .filter((line) => line.length > 0);
    }

    function errorText(t: Translate, error: UiError): string {
      const key =
        error.code !== undefined && Object.hasOwn(ERROR_KEYS, error.code)
          ? ERROR_KEYS[error.code]
          : undefined;
      if (key !== undefined) return t(key);
      if (typeof error.message === 'string' && error.message.length > 0) return error.message;
      return t('errorGeneric');
    }

    async function readResponse(res: Response): Promise<SettingsResponse> {
      let data: unknown = null;
      try {
        const text = await res.text();
        data = text.length > 0 ? (JSON.parse(text) as unknown) : null;
      } catch {
        data = null;
      }
      const record = isRecord(data) ? data : {};
      if (!res.ok) {
        const code = typeof record.code === 'string' ? record.code : undefined;
        const message = typeof record.message === 'string' ? record.message : '';
        if (res.status === 401) {
          throw {
            code: 'unauthenticated',
            message,
          } satisfies UiError;
        }
        if (res.status === 403 && code !== 'forbidden') {
          throw {
            code: 'forbidden_transport',
            message,
          } satisfies UiError;
        }
        if (res.status === 503 && code === undefined) {
          throw {
            code: 'service_unavailable',
            message,
          } satisfies UiError;
        }
        throw {
          code: code ?? 'request_failed',
          message: message || 'HTTP ' + res.status,
        } satisfies UiError;
      }
      if (record.ok !== true) {
        throw {
          code: typeof record.code === 'string' ? record.code : 'request_failed',
          message: typeof record.message === 'string' ? record.message : '',
        } satisfies UiError;
      }
      return data as SettingsResponse;
    }

    async function fetchState(): Promise<SettingsResponse> {
      const res = await fetch(API, {
        method: 'GET',
        credentials: 'same-origin',
        cache: 'no-store',
        headers: { accept: 'application/json' },
      });
      return readResponse(res);
    }

    async function postState(body: SaveRequest): Promise<SettingsResponse> {
      const res = await fetch(API, {
        method: 'POST',
        credentials: 'same-origin',
        cache: 'no-store',
        headers: { accept: 'application/json', 'content-type': 'application/json' },
        body: JSON.stringify(body),
      });
      return readResponse(res);
    }

    function createSettingsPage(t: Translate): () => ReactNode {
      return function SettingsPage(): ReactNode {
        const idBase = useId();
        const mountedRef = useRef(true);
        const [loading, setLoading] = useState(true);
        const [loaded, setLoaded] = useState(false);
        const [loadError, setLoadError] = useState<UiError | null>(null);
        const [error, setError] = useState<UiError | null>(null);
        const [notice, setNotice] = useState<string | null>(null);
        const [saving, setSaving] = useState(false);
        const [refreshing, setRefreshing] = useState(false);
        const [tokenConfigured, setTokenConfigured] = useState(false);
        const [connection, setConnection] = useState<ConnectionView | null>(null);
        const [mode, setMode] = useState<SettingsMode>('http');
        const [url, setUrl] = useState('');
        const [command, setCommand] = useState('');
        const [argsText, setArgsText] = useState('');
        const [token, setToken] = useState('');
        const [rawConfig, setRawConfig] = useState('');

        const applyConfig = useCallback((config: PublicConfig | undefined): void => {
          if (config === undefined) return;
          setMode(config.mode === 'stdio' ? 'stdio' : 'http');
          setUrl(typeof config.url === 'string' ? config.url : '');
          setCommand(typeof config.command === 'string' ? config.command : '');
          setArgsText(Array.isArray(config.args) ? config.args.join('\n') : '');
        }, []);

        const refreshState = useCallback(
          async ({
            resetForm = false,
            quiet = false,
            spinner = false,
          }: { resetForm?: boolean; quiet?: boolean; spinner?: boolean } = {}): Promise<void> => {
            if (spinner) setRefreshing(true);
            try {
              const data = await fetchState();
              if (!mountedRef.current) return;
              setTokenConfigured(Boolean(data.tokenConfigured));
              setConnection(data.connection ?? { state: 'missing' });
              if (resetForm) {
                applyConfig(data.config);
                setToken('');
                setRawConfig('');
                setLoaded(true);
                setLoadError(null);
                setLoading(false);
              }
            } catch (caught) {
              if (!mountedRef.current) return;
              if (!quiet) {
                if (resetForm) setLoadError(toUiError(caught));
                else setError(toUiError(caught));
              }
              if (resetForm) setLoading(false);
            } finally {
              if (mountedRef.current && spinner) setRefreshing(false);
            }
          },
          [applyConfig],
        );

        const loadInitial = useCallback(async (): Promise<void> => {
          setLoading(true);
          setLoadError(null);
          await refreshState({ resetForm: true });
        }, [refreshState]);

        useEffect(() => {
          mountedRef.current = true;
          void loadInitial();
          return () => {
            mountedRef.current = false;
          };
        }, [loadInitial]);

        useEffect(() => {
          if (saving || !loaded || !connection) return undefined;
          if (connection.state !== 'connecting' && connection.state !== 'reconnecting') {
            return undefined;
          }
          const timer = setInterval(() => {
            void refreshState({ quiet: true });
          }, 1200);
          return () => clearInterval(timer);
        }, [connection, loaded, refreshState, saving]);

        async function handleSubmit(event: FormEvent): Promise<void> {
          event.preventDefault();
          if (saving || loading) return;
          setError(null);
          setNotice(null);
          const trimmedToken = token.trim();
          const payload: SaveRequest =
            mode === 'advanced'
              ? {
                  mode: 'advanced',
                  rawConfig,
                  ...(trimmedToken ? { token: trimmedToken } : {}),
                }
              : mode === 'stdio'
                ? {
                    mode: 'stdio',
                    url: url.trim(),
                    command: command.trim(),
                    args: splitArgs(argsText),
                    ...(trimmedToken ? { token: trimmedToken } : {}),
                  }
                : {
                    mode: 'http',
                    url: url.trim(),
                    ...(trimmedToken ? { token: trimmedToken } : {}),
                  };
          setSaving(true);
          try {
            const data = await postState(payload);
            if (!mountedRef.current) return;
            if (data.config) applyConfig(data.config);
            setMode(
              data.config?.mode === 'stdio'
                ? 'stdio'
                : data.config?.mode === 'http'
                  ? 'http'
                  : mode,
            );
            setToken('');
            setRawConfig('');
            setTokenConfigured(Boolean(data.tokenConfigured));
            setNotice(t('saved'));
            setConnection({ state: 'connecting' });
            setLoaded(true);
            setLoadError(null);
          } catch (caught) {
            if (mountedRef.current) setError(toUiError(caught));
          } finally {
            if (mountedRef.current) setSaving(false);
          }
        }

        const state = connection?.state ?? 'missing';
        const stateKey: LocaleKey = Object.hasOwn(STATE_KEYS, state)
          ? STATE_KEYS[state]
          : 'stateUnknown';
        let statusText: string = t(stateKey);
        if (state === 'connected') {
          statusText += ' · ' + (connection?.toolCount ?? 0) + ' ' + t('toolUnit');
        }

        const header = h(
          'div',
          { className: 'ch-head' },
          h('h2', null, t('title')),
          h('p', { className: 'ch-lead' }, t('description')),
        );

        if (loading) {
          return h(
            'div',
            { className: 'ch-settings' },
            header,
            h('p', { className: 'ch-loading', role: 'status' }, t('loading')),
          );
        }

        if (!loaded) {
          return h(
            'div',
            { className: 'ch-settings' },
            header,
            h(
              'div',
              { className: 'ch-card' },
              h(
                'div',
                { className: 'ch-alert ch-alert-error', role: 'alert' },
                h('strong', null, t('loadErrorTitle')),
                h(
                  'div',
                  null,
                  loadError && loadError.code !== undefined && Object.hasOwn(ERROR_KEYS, loadError.code)
                    ? errorText(t, loadError)
                    : t('loadError'),
                ),
              ),
              h(
                'div',
                { className: 'ch-actions' },
                h(
                  'button',
                  { type: 'button', className: 'ch-primary', onClick: loadInitial },
                  t('retry'),
                ),
              ),
            ),
          );
        }

        const tokenHintParts = [
          tokenConfigured ? t('tokenConfigured') : t('tokenMissing'),
          t('tokenHint'),
        ];
        if (mode === 'advanced') tokenHintParts.push(t('tokenAdvancedHint'));

        const tokenField = h(
          'div',
          { className: 'ch-field' },
          h('label', { className: 'ch-label', htmlFor: `${idBase}-token` }, t('tokenLabel')),
          h('input', {
            id: `${idBase}-token`,
            type: 'password',
            className: 'ch-input',
            value: token,
            onChange: (event: ChangeEvent<HTMLInputElement>) => setToken(event.target.value),
            placeholder: tokenConfigured
              ? t('tokenPlaceholderConfigured')
              : t('tokenPlaceholderEmpty'),
            autoComplete: 'new-password',
            spellCheck: false,
            disabled: saving,
          }),
          h('p', { className: 'ch-hint' }, tokenHintParts.join(' ')),
        );

        const urlField = h(
          'div',
          { className: 'ch-field' },
          h(
            'label',
            { className: 'ch-label', htmlFor: `${idBase}-url` },
            mode === 'stdio' ? t('urlLabelStdio') : t('urlLabelHttp'),
          ),
          h('input', {
            id: `${idBase}-url`,
            type: 'url',
            className: 'ch-input',
            value: url,
            onChange: (event: ChangeEvent<HTMLInputElement>) => setUrl(event.target.value),
            placeholder: 'http://127.0.0.1:43180/mcp',
            spellCheck: false,
            disabled: saving,
          }),
          h('p', { className: 'ch-hint' }, t('urlHint')),
        );

        let methodFields;
        if (mode === 'advanced') {
          methodFields = h(
            'div',
            { className: 'ch-field' },
            h('label', { className: 'ch-label', htmlFor: `${idBase}-raw` }, t('advancedLabel')),
            h('textarea', {
              id: `${idBase}-raw`,
              className: 'ch-textarea',
              value: rawConfig,
              onChange: (event: ChangeEvent<HTMLTextAreaElement>) =>
                setRawConfig(event.target.value),
              placeholder: t('advancedPlaceholder'),
              spellCheck: false,
              wrap: 'off',
              disabled: saving,
            }),
            h('p', { className: 'ch-hint' }, t('advancedHint')),
          );
        } else if (mode === 'stdio') {
          methodFields = h(
            React.Fragment,
            null,
            urlField,
            h(
              'div',
              { className: 'ch-field' },
              h(
                'label',
                { className: 'ch-label', htmlFor: `${idBase}-command` },
                t('commandLabel'),
              ),
              h('input', {
                id: `${idBase}-command`,
                type: 'text',
                className: 'ch-input',
                value: command,
                onChange: (event: ChangeEvent<HTMLInputElement>) =>
                  setCommand(event.target.value),
                spellCheck: false,
                disabled: saving,
              }),
              h('p', { className: 'ch-hint' }, t('commandHint')),
            ),
            h(
              'div',
              { className: 'ch-field' },
              h('label', { className: 'ch-label', htmlFor: `${idBase}-args` }, t('argsLabel')),
              h('textarea', {
                id: `${idBase}-args`,
                className: 'ch-textarea',
                value: argsText,
                onChange: (event: ChangeEvent<HTMLTextAreaElement>) =>
                  setArgsText(event.target.value),
                spellCheck: false,
                wrap: 'off',
                rows: 4,
                style: { minHeight: '92px' },
                disabled: saving,
              }),
              h('p', { className: 'ch-hint' }, t('argsHint')),
            ),
          );
        } else {
          methodFields = urlField;
        }

        return h(
          'div',
          { className: 'ch-settings' },
          header,
          h(
            'section',
            { className: 'ch-card', 'aria-label': t('connectionLabel') },
            h(
              'div',
              { className: 'ch-statusbar' },
              h(
                'div',
                { className: 'ch-status', role: 'status', 'aria-live': 'polite' },
                h('span', { className: 'ch-dot', 'data-state': state, 'aria-hidden': true }),
                h('span', { className: 'ch-status-text' }, statusText),
              ),
              h(
                'button',
                {
                  type: 'button',
                  className: 'ch-secondary',
                  onClick: () => refreshState({ spinner: true }),
                  disabled: refreshing || saving,
                },
                refreshing ? t('refreshing') : t('refresh'),
              ),
            ),
            connection?.message
              ? h(
                  'p',
                  {
                    className: 'ch-connection-message',
                    'data-error': connection.state === 'failed' ? 'true' : undefined,
                  },
                  connection.message,
                )
              : null,
          ),
          error
            ? h('div', { className: 'ch-alert ch-alert-error', role: 'alert' }, errorText(t, error))
            : null,
          notice ? h('div', { className: 'ch-alert ch-alert-ok', role: 'status' }, notice) : null,
          h(
            'form',
            { className: 'ch-form', onSubmit: handleSubmit, noValidate: true },
            h(
              'div',
              { className: 'ch-card' },
              h(
                'fieldset',
                { className: 'ch-fieldset' },
                h('legend', { className: 'ch-label' }, t('modeLabel')),
                h(
                  'div',
                  { className: 'ch-modes', role: 'group', 'aria-label': t('modeLabel') },
                  ...TABS.map(([id, labelKey]) =>
                    h(
                      'button',
                      {
                        key: id,
                        type: 'button',
                        className: 'ch-mode',
                        'aria-pressed': mode === id ? 'true' : 'false',
                        onClick: () => setMode(id),
                        disabled: saving,
                      },
                      t(labelKey),
                    ),
                  ),
                ),
              ),
              methodFields,
              tokenField,
            ),
            h(
              'div',
              { className: 'ch-actions' },
              h(
                'button',
                { type: 'submit', className: 'ch-primary', disabled: saving },
                saving ? t('saving') : t('save'),
              ),
              h('p', { className: 'ch-hint' }, t('statusHint')),
            ),
          ),
        );
      };
    }

    return {
      inject: ['slots', 'locale'],
      apply(ctx) {
        const t = ctx.locale.bind(NS);
        ctx.effect(
          () => ctx.locale.register(NS, { zh, en }),
          'computer-history: settings dictionaries',
        );
        ctx.effect(() => {
          const style = document.createElement('style');
          style.setAttribute('data-plugin-style', 'dsh-computer-history-harness');
          style.textContent = CSS;
          document.head.appendChild(style);
          return () => style.remove();
        }, 'computer-history: settings styles');
        const SettingsPage = createSettingsPage(t);
        ctx.slots.inject('settings.section', () =>
          ctx.slots.register(
            {
              name: 'settings.section',
              id: 'computer-history',
              order: 42,
              label: () => t('nav'),
              locale: NS,
            },
            SettingsPage,
          ),
        );
      },
    } satisfies ClientPlugin;
  },
});
