import Foundation
import Testing
@testable import AgentKit

struct AgentErrorClassifierTests {
    @Test func detectsKeyRejectedWithAndWithoutModelSegment() {
        #expect(AgentErrorClassifier.isKeyRejected(
            #"agent failed after 0 step(s): invalid x-api-key (HTTP 401: {"type":"error"})"#
        ))
        #expect(AgentErrorClassifier.isKeyRejected(
            #"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: invalid x-api-key (HTTP 401: {"type":"error"})"#
        ))
        #expect(AgentErrorClassifier.isKeyRejected(
            #"agent failed after 1 step(s) on openai/gpt-4o: Incorrect API key provided: sk-ab***yz. (HTTP 401: {})"#
        ))
        #expect(!AgentErrorClassifier.isKeyRejected(
            #"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: Your organization does not have access (HTTP 403: {})"#
        ))
        #expect(!AgentErrorClassifier.isKeyRejected("git push failed (HTTP 401: Bad credentials)"))
        #expect(!AgentErrorClassifier.isKeyRejected(#"agent failed after 0 step(s): max_tokens: 401 is too many (HTTP 400: {})"#))
    }

    @Test func detectsAuthErrorsOn401And403() {
        #expect(AgentErrorClassifier.isAuthError(
            #"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: invalid x-api-key (HTTP 401: {})"#
        ))
        #expect(AgentErrorClassifier.isAuthError(
            #"agent failed after 0 step(s) on openai/gpt-4o: forbidden (HTTP 403: {})"#
        ))
        #expect(!AgentErrorClassifier.isAuthError(
            #"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: Overloaded (HTTP 529: {})"#
        ))
    }

    @Test func formatsFriendlyBridgeRepliesWithoutRawJSONOrKeys() {
        let anthropic = AgentErrorClassifier.friendlyBridgeReply(
            #"Sorry, that didn't work: agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: invalid x-api-key (HTTP 401: {"type":"error","error":{"type":"authentication_error"}})"#
        )
        #expect(anthropic == "Your Anthropic API key was rejected. Check your key in Peel settings.")

        let openai = AgentErrorClassifier.friendlyBridgeReply(
            #"Sorry, that didn't work: agent failed after 0 step(s) on openai/gpt-4o: Incorrect API key provided: sk-ab***yz. See https://platform.openai.com/account/api-keys. (HTTP 401: {"error":{"code":"invalid_api_key"}})"#
        )
        #expect(openai == "Your OpenAI API key was rejected. Check your key in Peel settings.")
        #expect(openai?.contains("sk-") == false)
        #expect(openai?.contains("{") == false)

        let generic = AgentErrorClassifier.friendlyBridgeReply(
            #"Sorry, that didn't work: agent failed after 0 step(s): User not found. (HTTP 401: {"error":{"code":401}})"#
        )
        #expect(generic == "Your model API key was rejected. Check your key in Peel settings.")

        #expect(AgentErrorClassifier.friendlyBridgeReply("Hello, how can I help?") == nil)
        #expect(AgentErrorClassifier.friendlyBridgeReply(
            #"Sorry, that didn't work: agent failed after 0 step(s): Overloaded (HTTP 529: {})"#
        ) == nil)
    }

    @Test func formatsAgentDMMessageForLocalRunFailures() {
        let keyErr = AgentErrorClassifier.agentDMMessage(
            for: #"agent failed after 0 step(s) on anthropic/claude-sonnet-4-5: invalid x-api-key (HTTP 401: {})"#
        )
        #expect(keyErr == "Your Anthropic API key was rejected. Check your key in Peel settings.")

        let noModel = AgentErrorClassifier.agentDMMessage(
            for: "agent: no model connected (STRUT_DEFAULT_MODEL is not set)"
        )
        #expect(noModel == "No model is connected. Connect one in Peel settings.")

        let other = AgentErrorClassifier.agentDMMessage(
            for: #"agent failed after 2 step(s) on openai/gpt-4o: Overloaded (HTTP 529: {"type":"error"})"#
        )
        #expect(other == "The assistant couldn't reply: Overloaded")
    }
}
