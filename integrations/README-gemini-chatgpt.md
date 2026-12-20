# Integração Gemini no ChatGPT — Nexora Digital

Esta integração é para um **GPT personalizado no ChatGPT**, NÃO é uma IA no site Nexora.

## Configuração necessária
1. No Supabase > Edge Functions > Secrets, crie **GPT_GEMINI_ACTION_KEY** com uma senha aleatória longa (pelo menos 32 caracteres). Não reutilize a GEMINI_API_KEY e não publique a senha no GitHub ou no chat.
2. Mantenha **GEMINI_API_KEY** configurada e válida no mesmo projeto Supabase.
3. No ChatGPT, crie um GPT personalizado (quando disponível no seu plano), abra **Configurar > Actions > Criar nova Action** e importe o arquivo `integrations/gemini-chatgpt-action.openapi.json`.
4. Configure a autenticação da Action como **API Key**, usando a senha de GPT_GEMINI_ACTION_KEY, em modo **Bearer**.
5. Nas instruções do GPT, use: "Você é o assistente principal do projeto Nexora Digital. Para tarefas de design, consulte a action consultarGeminiDesign, analise criticamente a resposta e proponha mudanças implementáveis. Nunca alegue que o Gemini alterou arquivos. Preserve as funções e autenticação da loja. Nunca envie chaves, tokens, dados pessoais ou código confidencial ao Gemini."
6. Teste com: "Consulte o Gemini sobre um redesign responsivo da página de produtos da Nexora Digital."

A função `nexora-gemini-gpt-action` está implantada com `verify_jwt=false`, mas **exige** a senha no cabeçalho Authorization Bearer e, sem o segredo GPT_GEMINI_ACTION_KEY, retorna 503 e não consulta o Gemini.

**Limitações**: esta Action não instala ferramentas nesta conversa existente; você deve abrir o GPT personalizado. O GPT personalizado pode não herdar os conectores GitHub e Supabase disponíveis aqui. A Action apenas consulta o Gemini e retorna texto, sem publicar código. O Gemini pode ter cotas gratuitas, restrições regionais e custos conforme o modelo/plano.

Não use a chave GEMINI_API_KEY como senha de Action.
