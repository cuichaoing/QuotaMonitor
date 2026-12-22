//
//  QuotaError.swift
//  QuotaMonitor
//
//  Created by AgentForge on 2026-06-17.
//  统一的配额查询错误类型
//

import Foundation

public enum QuotaError: LocalizedError, Sendable {
    case keyMissing(ProviderKind)
    case keyInvalid(ProviderKind)
    case rateLimited(ProviderKind, retryAfter: TimeInterval?)
    case serverError(ProviderKind, statusCode: Int, message: String?)
    case decodingFailed(ProviderKind, underlying: String)
    case networkUnreachable(ProviderKind, underlying: String? = nil)
    case mockDisabled(ProviderKind)
    case cancelled
    case unknown(ProviderKind, underlying: String)
    /// 网页会话型平台（Gemini）：尚未登录
    case sessionMissing(ProviderKind)
    /// 网页会话型平台（Gemini）：登录已过期，需重新登录
    case sessionExpired(ProviderKind)

    public var errorDescription: String? {
        switch self {
        case .keyMissing(let p):
            return "\(p.displayName) 未配置 API Key"
        case .keyInvalid(let p):
            return "\(p.displayName) API Key 无效（401）"
        case .rateLimited(let p, let r):
            if let r {
                return "\(p.displayName) 限流，\(Int(r))s 后重试"
            }
            return "\(p.displayName) 限流"
        case .serverError(let p, let code, let msg):
            return "\(p.displayName) 服务端错误 \(code): \(msg ?? "")"
        case .decodingFailed(let p, let u):
            return "\(p.displayName) 响应解析失败：\(u)"
        case .networkUnreachable(let p, let u):
            if let u {
                return "\(p.displayName) 网络不可达（\(u)）"
            }
            return "\(p.displayName) 网络不可达"
        case .mockDisabled(let p):
            return "\(p.displayName) mock 未启用"
        case .cancelled:
            return "已取消"
        case .unknown(let p, let u):
            return "\(p.displayName) 未知错误：\(u)"
        case .sessionMissing(let p):
            return "\(p.displayName) 尚未登录网页版"
        case .sessionExpired(let p):
            return "\(p.displayName) 登录已过期，请重新登录"
        }
    }

    /// 是否可在下一轮自动重试
    public var isRetryable: Bool {
        switch self {
        case .rateLimited, .networkUnreachable:
            return true
        case .sessionExpired:
            // 过期后每轮仍可重试：Google 侧会话偶尔自愈（如其他设备续期），
            // 重试成本受 GeminiSessionManager 的 5 分钟抓取下限约束
            return true
        case .serverError(_, let code, _):
            return code >= 500
        default:
            return false
        }
    }

    /// 是否用户可操作（Key 缺失 / 无效），需引导去设置页
    public var isUserActionable: Bool {
        switch self {
        case .keyMissing, .keyInvalid, .sessionMissing, .sessionExpired:
            return true
        default:
            return false
        }
    }

    /// 是否属于「会话问题」（未登录 / 登录过期）
    ///
    /// 【为什么要单独分一类】会话问题**不是机器故障**：
    ///   - 网络断连 / 超时 / 限流 / 5xx → 红色 `!`，机器自己会恢复，等着就行
    ///   - 未登录 / 登录过期 → 橙色 `↻`，**必须人去重新登录**，等着不会好
    /// 混成一个符号的话，用户只能逐个平台点开 Popup 才知道发生了什么。
    public var isSessionIssue: Bool {
        switch self {
        case .sessionMissing, .sessionExpired:
            return true
        default:
            return false
        }
    }
}
