mod cli;
mod cmd_monitor;
mod cmd_ops;
mod cmd_remote;
mod cmd_serve;
mod cmd_ws;
mod fastpath;
mod scan_cache;

use std::io::{self, Write};
use std::process::ExitCode;

use clap::Parser;
use server::openapi::render_openapi_json;
use sys::fs_atomic::write_atomic;

use crate::cli::{Cli, Commands, OpenapiArgs};
use crate::cmd_monitor::{run_local, run_monitor};
use crate::cmd_ops::{run_doctor_sync, run_mcp, run_quota, run_setup_sync, run_skill};
use crate::cmd_serve::run_serve;
use crate::fastpath::{run_hook, run_statusline};

// 固定挂载 mimalloc，避免 musl 静态编译默认分配器在高频碎片分配下 RSS 只涨不还。
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn main() -> ExitCode {
    let cli = Cli::parse();

    // 关键冷启动红线：hook、statusline、openapi、doctor 与 setup 走纯同步路径直接返回，绝不初始化 tokio 线程池。
    match cli.command {
        Commands::Hook(args) => {
            run_hook(&args);
            ExitCode::SUCCESS
        }
        Commands::Statusline(args) => {
            run_statusline(&args);
            ExitCode::SUCCESS
        }
        Commands::Openapi(args) => match run_openapi(&args) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                if let Err(_write_err) = writeln!(io::stderr(), "导出 OpenAPI v2 规范失败: {err}")
                {
                    // 标准错误管道已关闭时直接返回错误退出码
                }
                ExitCode::FAILURE
            }
        },
        Commands::Doctor(args) => match run_doctor_sync(&args) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                if let Err(_write_err) = writeln!(io::stderr(), "诊断执行失败: {err}") {
                    // 标准错误管道已关闭时直接返回错误退出码
                }
                ExitCode::FAILURE
            }
        },
        Commands::Setup(args) => match run_setup_sync(&args) {
            Ok(()) => ExitCode::SUCCESS,
            Err(err) => {
                if let Err(_write_err) = writeln!(io::stderr(), "代理钩子配置失败: {err}") {
                    // 标准错误管道已关闭时直接返回错误退出码
                }
                ExitCode::FAILURE
            }
        },
        async_cmd => run_with_async_runtime(async_cmd),
    }
}

fn run_openapi(args: &OpenapiArgs) -> anyhow::Result<()> {
    let mut rendered = render_openapi_json(!args.compact)?;
    rendered.push('\n');

    if let Some(out_path) = args.output.as_deref() {
        write_atomic(out_path, rendered.as_bytes())?;
    } else {
        let mut stdout = io::stdout().lock();
        stdout.write_all(rendered.as_bytes())?;
        stdout.flush()?;
    }
    Ok(())
}

fn init_tracing() {
    let filter = tracing_subscriber::EnvFilter::try_from_default_env()
        .unwrap_or_else(|_| tracing_subscriber::EnvFilter::new("info"));
    if let Err(_err) = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_writer(io::stderr)
        .try_init()
    {
        // 全局日志订阅器仅首次初始化生效
    }
}

fn run_with_async_runtime(command: Commands) -> ExitCode {
    init_tracing();

    // 按子命令角色限制 Tokio 工作线程与阻塞池规模，避免单机本地模式因多余线程与分配器分段拉高常驻内存。
    let (workers, max_blocking) = match &command {
        Commands::Serve(_) => {
            let cpus = std::thread::available_parallelism()
                .map(std::num::NonZeroUsize::get)
                .unwrap_or(2);
            (cpus.clamp(2, 4), 16)
        }
        _ => (2, 4),
    };

    let runtime = match tokio::runtime::Builder::new_multi_thread()
        .worker_threads(workers)
        .max_blocking_threads(max_blocking)
        .enable_all()
        .build()
    {
        Ok(rt) => rt,
        Err(err) => {
            tracing::error!(error = %err, "构建 tokio 异步运行时失败");
            return ExitCode::FAILURE;
        }
    };

    let result: anyhow::Result<ExitCode> = runtime.block_on(async move {
        match command {
            Commands::Serve(args) => {
                run_serve(args).await?;
                Ok(ExitCode::SUCCESS)
            }
            Commands::Monitor(args) => run_monitor(args).await,
            Commands::Local(args) => run_local(args).await,
            Commands::Mcp(args) => {
                run_mcp(args).await?;
                Ok(ExitCode::SUCCESS)
            }
            Commands::Skill(args) => {
                run_skill(args).await?;
                Ok(ExitCode::SUCCESS)
            }
            Commands::Quota(args) => {
                run_quota(args).await?;
                Ok(ExitCode::SUCCESS)
            }
            Commands::Hook(_)
            | Commands::Statusline(_)
            | Commands::Openapi(_)
            | Commands::Doctor(_)
            | Commands::Setup(_) => Ok(ExitCode::SUCCESS),
        }
    });

    match result {
        Ok(code) => code,
        Err(err) => {
            tracing::error!(error = %err, "子命令执行失败");
            ExitCode::FAILURE
        }
    }
}
