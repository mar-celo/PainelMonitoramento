# ==============================================================================.
# SOBRE -------
# ==============================================================================.

## Script criado para extração de dados do LideraGov para indicadores de

# i)   equidade de egressos por cor/origem étnica, pcd e sexo
# ii)  percentual de egressos com gratificações
# iii) percentual de egressos com funções

## Este script apenas extrai os dados e os salva em uma base no bd_coest
## cálculo no script 'calculo_indicadores_lideragov.R'

## Relatórios de referência:

# 1. https://painelmonitoramento-dev.dth.api.gov.br/relatorios/indicador_11_equidade_distribuicao.html
# 2. https://painelmonitoramento-dev.dth.api.gov.br/relatorios/indicador_17_equidade_ingressos.html



# ==============================================================================.
# A. CONFIGURAÇÕES INICIAIS E BIBLIOTECAS -------
# ==============================================================================.

rm(list = ls()); gc()
# abre pacotes-------------------------------------------------------------

library(dplyr)
library(data.table)
library(reticulate)
library(sparklyr)
library(stringr)
library(lubridate)
library(DBI)
library(sparklyr)
library(stringr)
library(reticulate)
library(janitor)
library(readxl)
library(geobr)
library(basedosdados)

# objetos e diretório  --------------------------------------------------------
output_pfgp <- file.path('data-raw','data_pfgp')
dir.create(output_pfgp,showWarnings = F)


# ==============================================================================.
# B. CONEXÃO as fontes de dados -------
# ==============================================================================.

use_virtualenv(Sys.getenv("venv_path"), required = TRUE)
sc <- spark_connect(
  master     = Sys.getenv("master"),
  method     = Sys.getenv("method"),
  cluster_id = Sys.getenv("cluster_id"),
  token      = Sys.getenv("token_databricks3"),
  envname    = Sys.getenv("venv_path")
)

Sys.sleep(2)

#### > conexão com dados LideraGov -----

participantes <- spark_read_parquet(
  sc,
  name = "tmp_parquet_abfss",
  path = "abfss://ouro@stomgiprd.dfs.core.windows.net/BD_LIDERAGOV/infos_lidera_gov/")




# Removendo duplicatas e definindo datas do Lideragov
lideragov_nodup <-
  participantes %>%
  select(nu_cpf,
         no_servidor,
         edicao,
         mes) %>%
  mutate(dt_inicio = to_date(mes,'dd/MM/yyyy'),
         mes_inicio_lidera = as.integer(date_format(dt_inicio,'yyyyMM')),
         mes_fim_lidera    = as.integer(date_format(add_months(dt_inicio, 9), "yyyyMM"))
         ) %>%
  distinct()



#### > dados para extração dos tabelões no SIAPE -----

## agregados mínimos para os indicadores
agreg_min <- c(# "CO_ORGAO",
  # "SG_ORGAO",
  # "NO_ORGAO",
  # "NO_NATUREZA_JURIDICA",
  'pcd',
  'NO_COR_ORIGEM_ETNICA',
  'CO_SEXO'
) %>%
  tolower()

## Conexão para tabelão do Denis
tabelao_denis <- sdf_sql(sc,"SELECT * FROM `mgi-prata`.cginf_prata.vw001_tabelao_serv") %>%
  # pegando colunas específicas do tabelão, incluindo o mês de competência
  select(nu_cpf,
         compet,
         co_orgao,
         mat_serv,
         co_crh_matricula,
         var_0001_situacao,
         var_0048_qtd_serv_p,
         co_grupo_deficiencia_fisica,
         no_cor_origem_etnica,
         co_sexo,
         sg_funcao,
         sg_niv_fun
         ) %>%
  distinct() %>%
  mutate(pcd = ifelse(co_grupo_deficiencia_fisica %in% 0,
                      "Pessoa SEM deficiência",
                      "Pessoa COM deficiência"),

         # sexo como 'Homens' ou 'Mulheres
         sexo = ifelse(co_sexo == "F","Mulheres","Homens"),

         ## cor/origem étnica agregando pretos e pardos em negros
         no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                          "NEGRA",
                                          no_cor_origem_etnica))


## agregando e salvando
tabelao_denis %>%
  group_by(compet,
           co_sexo,
           sexo,
           no_cor_origem_etnica,
           no_cor_origem_etnica_ag,
           pcd) %>%
  summarise(n = n()) %>%
  collect() %>%
  setDT() -> lidera_equidade_tab

saveRDS(lidera_equidade_tab,'data-raw/data_pfgp/lidera_equidade_tab.rds')

## meses disponíveis no tabelão
meses_tabelao <- tabelao_denis %>%
  mutate(ano = as.numeric(substr(compet,1,4)),
         mes = as.numeric(substr(compet,5,6))) %>%
  select(ano,mes) %>%
  distinct() %>%
  collect() %>%
  setDT() %>%
  setorder(ano,mes) %>%
  .[,`:=`(compet = as.character(100*ano + mes),
          compet.i = 100*ano + mes)]

# ano corrente
ano_cor <- year(Sys.Date())

## meses de filtro do tabelão para indicadores de representatividade
meses_represent <- meses_tabelao[ano %in% ano_lideragov_fim,
                                 .(compet = tail(compet,1),
                                   compet.i = tail(compet.i,1)),
                                 .(ano)]

## tabelão cruzado com lideragov
tabelao_lidera <-
  left_join(
    lideragov_nodup,
    tabelao_denis,
    by = c('nu_cpf')
  ) %>%
  mutate(nu_matricula_ficha_fina_hist =
           paste0(compet,
                  co_orgao,
                  ifelse(nchar(mat_serv) == 6 ,"0",""),
                  mat_serv))

#### > Download base de gratificações --------

## preparando links
link_dadosgov_grat <- "https://repositorio.dados.gov.br/segrt/gratificacoes/"
datas_disponiveis <- seq(as.Date('20210801',"%Y%m%d"),Sys.Date() - months(1)) %>%
  format("%Y%m") %>%
  unique()
subpasta <- ifelse(substr(datas_disponiveis,1,4) == '2026','2026/',"")

## lista de todos os links
links_disponiveis <-
  paste0(link_dadosgov_grat,
         subpasta,
         'Gratificacoes_',
         datas_disponiveis,
         ".csv")

## baixando tudo e pegando relação única de gratificações
sapply(links_disponiveis,
       function(lnk){
         tf <- tempfile()
         teste_dw <- try(download.file(url = lnk,destfile = tf),silent = T)
         if(inherits(teste_dw,"try-error")) return(NULL)

         Sys.sleep(0.5)

         dadosvov_grat.dt <- fread(tf,encoding = 'Latin-1')
         dadosvov_grat.dt[,.(compet  = gsub("(.*Gratificacoes_)|(\\.csv)","",lnk),
                             NOME_RUBRICA)] %>%
           unique %>%
           return()
       },
       simplify = F) %>%
  rbindlist(fill = T) -> lista_rubricas




#### > conexão com dados da ficha financeira (só rendimentos, sem descontos) -----

## descrições das rubricas
dim_rubrica <- sdf_sql(sc,"SELECT * FROM `mgi-ouro`.`bd_siape_financeiro`.`rubrica`") %>%
  select(co_rubrica,
         no_rubrica,
  ) %>%
  distinct()

## breve checagem de descrições que não estão na base de rubricas
nomes_rubricas <- dim_rubrica %>% select(no_rubrica) %>% distinct() %>% collect() %>% unlist()
lista_rubricas[,setdiff(NOME_RUBRICA , nomes_rubricas) %>% unique] -> lista_fora
if(length(lista_fora) > 0) warning("Há descrições de gratificações que não constam na base de rubricas")


## definindo na dim_rubrica quem está na lista de gratificações e cruzando base
rubricas_gov <- unique(lista_rubricas$NOME_RUBRICA)
dim_rubrica <- filter(dim_rubrica,no_rubrica %in% rubricas_gov)


## ficha financeira dos egressos do lideragov
matriculas_lidera <- select(tabelao_lidera,nu_matricula_ficha_fina_hist) %>% distinct()
ficha_financeira <- sdf_sql(sc,"SELECT * FROM `mgi-ouro`.`bd_siape_financeiro`.`ficha-fina`") %>%
  select(nu_matricula_ficha_fina_hist,
         in_rendimento_desconto,
         co_rubrica,
         va_rubrica
         ) %>%
  # juntando com matrículas construídas no tabelão
  left_join(matriculas_lidera,.,by = "nu_matricula_ficha_fina_hist") %>%
  # juntando com indicador de gratificação na rubrica
  inner_join(dim_rubrica,by = "co_rubrica")



#### > cruzando ficha financeira com tabelão do lideragov -----
tabelao_lidera_ficha <-
  left_join(tabelao_lidera,
            ficha_financeira,
            by = 'nu_matricula_ficha_fina_hist') %>%
  mutate(compet.i = as.integer(compet)) %>%
  mutate(antes_lidera = as.integer(compet) <= mes_inicio_lidera)

## última competência disponível antes do início do Lidera, e todas as posteriores
tabelao_lidera_ficha <-
  tabelao_lidera_ficha %>%
  group_by(nu_cpf,antes_lidera) %>%
  mutate(maior_mes_antes = max( as.integer(compet))) %>%
  ungroup()



## filtrando nas competências de interesse
tabelao_lidera_ficha <- filter(tabelao_lidera_ficha,!(antes_lidera & as.integer(compet) != maior_mes_antes))




# Salvar como tabela em mgi-ouro.bd_coest.tabelao_lideragov_ficha
spark_write_table(
  tabelao_lidera_ficha,
  name = "`mgi-ouro`.`bd_coest`.`tabelao_lideragov_ficha_funcao`",
  mode = "overwrite"
)

