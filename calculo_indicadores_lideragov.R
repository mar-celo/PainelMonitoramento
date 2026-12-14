# ==============================================================================.
# SOBRE -------
# ==============================================================================.

## Script criado para extração de dados do LideraGov para indicadores de

# i)   equidade de egressos por cor/origem étnica, pcd e sexo
# ii)  percentual de egressos com gratificações
# iii) percentual de egressos com funções

## Update dos dados via script 'extracao_dados__lideragov.R'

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


#### > Conexão com tabela na bd_coest -----
if(!exists("tabelao_lidera_ficha.dt")){
  lidera_equidade_tab <- readRDS('data-raw/data_pfgp/lidera_equidade_tab.rds')

  tabelao_lidera_ficha.dt <-
    sdf_sql(sc,"SELECT * FROM `mgi-ouro`.`bd_coest`.`tabelao_lideragov_ficha_funcao`") %>%
    collect() %>%
    setDT()
}


#### > Conexão provisória com dados de gratificação extraída via DW -----
por_cpf_dw <- read_xlsx("data-raw/data_pfgp/LideraGOV_Gratificacoes.xlsx",
                        skip = 5) %>%
  janitor::clean_names() %>%
  setDT() %>%
  .[,`:=`(compet = mes %>%
            paste0(" 01") %>%
            as.Date(format = "%b %Y %d") %>%
            format("%Y%m") %>%
            as.integer,
          nu_cpf = as.numeric(cpf_servidor))] %>%
  .[,ano := compet %/% 100]


# ==============================================================================.
# C. Ajustes e agregações ----
# ==============================================================================.

#### > Equivalência de funções-----

## tabela de equivalências da Luciana
de_para_funcoes <- read_xlsx("data-raw/data_pfgp/EquivalenciaFuncoes_dez26.xlsx") %>%
  janitor::clean_names() %>%
  setDT() %>%
  unique() %>%
  .[,sg_niv_fun := gsub("-(0{1,})","-",subnivel_funcao)]


## juntando com tabelão
tabelao_lidera_ficha.dt <- left_join(
  tabelao_lidera_ficha.dt,
  de_para_funcoes[,.(funcao,subnivel_funcao,sg_niv_fun,nivel_cce_fce)] %>% unique,
  by = c("sg_niv_fun")
)

## regras para nível NA: se não tem função, -1. Se tem, mas sem equivalencia, 0
tabelao_lidera_ficha.dt[,nivel_cce_fce :=
                          ifelse(is.na(sg_funcao),
                                 -1,
                                 ifelse(is.na(nivel_cce_fce),
                                        0,
                                        nivel_cce_fce)
                                 )]

## níveis de liderança
tabelao_lidera_ficha.dt[,nivel_lideranca := cut(nivel_cce_fce,
                                                breaks = c(-1,0,1,5,15,18),
                                                include.lowest = T,
                                                right = F,
                                                labels = c("Sem função",
                                                           "Com função não equivalente",
                                                           "Baixa Liderança",
                                                           "Média Liderança",
                                                           "Alta Liderança"),
                                                ordered = T)]


#### > Agregados por CPF -----

## por mês
por_cpf_mes <-
  tabelao_lidera_ficha.dt %>%
  # filter(var_0001_situacao %in% "ATIVO") %>%
  # variáveis por CPF
  group_by(nu_cpf,
           mes_inicio_lidera,
           mes_fim_lidera,
           co_sexo,
           no_cor_origem_etnica,
           pcd,
           compet
  ) %>%
  # agregados por CPF de coisas que podem variar por vínculo
  summarise(nvinc = n(),
            ativo = any(var_0001_situacao %in% "ATIVO",na.rm = T),
            gratificacao = any(!is.na(no_rubrica),na.rm = T),
            nivel_cce_fce = max(nivel_cce_fce),
            nivel_lideranca = max(nivel_lideranca)) %>%
  ungroup() %>%
  arrange(nu_cpf,
          compet) %>%
  # captando a última informação sociodemográfica de cada CPF
  group_by(nu_cpf) %>%
  mutate(co_sexo = tail(co_sexo,1),
         no_cor_origem_etnica = tail(no_cor_origem_etnica,1),
         pcd = tail(pcd,1)) %>%
  # jogando para a memória e aplicando modificações
  collect() %>%
  setDT()  %>%
  # compatibilizações de colunas
  .[,`:=`(
     # sexo como 'Homens' ou 'Mulheres
    sexo = ifelse(co_sexo == "F","Mulheres","Homens"),

    ## cor/origem étnica agregando pretos e pardos em negros
    no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                     "NEGRA",
                                     no_cor_origem_etnica)
  )] %>%
  .[,compet.i := as.integer(compet)]

## por ano
por_cpf_ano <-
  tabelao_lidera_ficha.dt  %>%
  # captando a última informação sociodemográfica de cada CPF
  group_by(nu_cpf) %>%
  mutate(co_sexo = tail(co_sexo,1),
         no_cor_origem_etnica = tail(no_cor_origem_etnica,1),
         pcd = tail(pcd,1)) %>%
  ungroup %>%
  mutate(ano = substr(compet,1,4)%>% as.numeric,
         ano_inicio_lidera = substr(mes_inicio_lidera,1,4) %>% as.numeric,
         ano_fim_lidera = substr(mes_fim_lidera,1,4)%>% as.numeric) %>%
  arrange(nu_cpf,compet) %>%
  group_by(nu_cpf,
           co_sexo,
           no_cor_origem_etnica,
           pcd,
           ano_inicio_lidera,
           ano_fim_lidera,
           ano) %>%
  summarise(ativo = any(var_0001_situacao %in% "ATIVO",na.rm = T),
            gratificacao = any(!is.na(no_rubrica),na.rm = T),
            # maior nível de CCE/FCE no ano
            nivel_cce_fce = max(nivel_cce_fce),
            nivel_lideranca = max(nivel_lideranca)) %>%
  ungroup() %>%
  arrange(nu_cpf,ano)%>%
  collect() %>%
  setDT()  %>%
  # compatibilizações de colunas
  .[,`:=`(
    # sexo como 'Homens' ou 'Mulheres
    sexo = ifelse(co_sexo == "F","Mulheres","Homens"),

    ## cor/origem étnica agregando pretos e pardos em negros
    no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                     "NEGRA",
                                     no_cor_origem_etnica)
  )]

## juntando com extração do DW (provisório)
por_cpf_gratifica <-
  left_join(por_cpf_mes %>%
              copy %>%
              # compatibilizando meses com DW
              mutate(
                compet = ifelse(compet == 202111,
                                202112,
                                ifelse(compet == 202610,
                                       202611,
                                       compet)
                                )
                )%>%
              filter(compet %in% unique(por_cpf_dw$compet)),
            por_cpf_dw[,.(nu_cpf,compet,gratificacao_dw = 1)] %>% unique())


### > meses do lideragov -----
## meses e anos do lideraGov (para extrair do Tabelão)
datas_lidera <- por_cpf_mes %>%
  select(mes_inicio_lidera,mes_fim_lidera) %>%
  unique()


meses_lideragov_ini <- datas_lidera$mes_inicio_lidera %>% sort %>% as.character()
meses_lideragov_fim <- datas_lidera$mes_fim_lidera %>%  sort %>% as.character()
ano_lideragov_fim <- (meses_lideragov_fim %>% as.numeric) %/% 100 %>% unique()



#### > LideraGov: agregados por variáveis e mês de encerramento -----
so_lidera_equidade_tab <-
  por_cpf_mes %>%
  filter(compet >= mes_fim_lidera) %>%
  group_by(compet,
           co_sexo,
           no_cor_origem_etnica,
           pcd) %>%
  summarise(n = n_distinct(nu_cpf),
            n_gratifica = sum(gratificacao))  %>%
  filter(compet %in% datas_lidera$mes_fim_lidera) %>%
  collect() %>%
  setDT() %>%
  # compatibilizações de colunas
  .[,`:=`(
    # sexo como 'Homens' ou 'Mulheres
    sexo = ifelse(co_sexo == "F","Mulheres","Homens"),

    ## cor/origem étnica agregando pretos e pardos em negros
    no_cor_origem_etnica_ag = ifelse(no_cor_origem_etnica %in% c("PRETA","PARDA"),
                                     "NEGRA",
                                     no_cor_origem_etnica)
  )]


#### > ajustes nas variáveis no tabelão e do lidera ----


# termos que significam NA como NA
categorias_interesse <- setdiff(names(lidera_equidade_tab),c('compet','lidera','n'))

lidera_equidade_tab[,c(categorias_interesse) :=
                      lapply(.SD,function(x){
                        ifelse(x %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'),
                               NA,
                               x)
                      }),
                    .SDcols = categorias_interesse
]



categorias_interesse2 <- c('pcd','no_cor_origem_etnica','no_cor_origem_etnica_ag','co_sexo','sexo')
so_lidera_equidade_tab[,c(categorias_interesse2) :=
                         lapply(.SD,function(x){
                           ifelse(x %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'),
                                  NA,
                                  x)
                         }),
                       .SDcols = categorias_interesse2]



#### >  equidades, proporções e chi-quadrados cruzados -----

## função para agregar nas variáveis de interesse e juntar com lidera
agrega_junta_lidera <- function(dt_siape,dt_lidera,vars.v,cruzados = T){
  if(cruzados){
    # agregando siape
    dt_siape_ag <- dt_siape[,.(n_siape = sum(n,na.rm = T)),
                            by = c('compet',vars.v)] %>%
      # percentuais no SIAPE
      .[,`:=`(p_siape = n_siape/sum(n_siape)),.(compet)]

    # agregando lidera
    dt_lidera_ag <- dt_lidera[,.(n_lidera = sum(n,na.rm = T)),
                              by = c(compet,vars.v)] %>%
      # percentuais no lidera
      .[,`:=`(p_lidera = n_lidera/sum(n_lidera,na.rm = T))]

    # juntando
    dt_ag <- inner_join(dt_siape_ag,dt_lidera_ag,by = c('compet',vars.v))


    # identificando onde tem vazios
    dt_ag[,any_vazio :=
            eval(
              parse(
                text =
                  paste0(
                    # "grepl(",
                    "(",
                    vars.v,
                    " %in% c(NA,'NAO_SE_APLICA','N�O INFORMADO'))",
                    collapse = "|"
                  )
              )
            )
    ]

  }else{

    # agregando siape
    dt_siape_ag <-
      melt(dt_siape,
           id.vars = c('compet','n'),
           measure.vars = vars.v,
           variable.name = 'variavel',
           value.name = 'categoria') %>%
      .[,.(n_siape = sum(n,na.rm = T)),
        by = c('compet','variavel','categoria')] %>%
      # percentuais no SIAPE
      .[,`:=`(p_siape = n_siape/sum(n_siape)),
        .(compet,variavel)]

    # agregando lidera
    dt_lidera_ag <-
      dt_lidera %>%
      copy %>%
      melt(id.vars = c('compet','n'),
           measure.vars = vars.v,
           variable.name = 'variavel',
           value.name = 'categoria') %>%
      .[,.(n_lidera = sum(n,na.rm = T)),
        by = c('compet', 'variavel','categoria')] %>%
      # percentuais no lidera
      .[,`:=`(p_lidera = n_lidera/sum(n_lidera,na.rm = T)),
        .(compet,variavel)]


    # juntando
    dt_ag <- inner_join(dt_siape_ag,dt_lidera_ag,by = c('compet',"variavel","categoria"))


    # identificando onde tem vazios
    dt_ag[,any_vazio := is.na(categoria) | grepl("(^| )((NA)|(NAO_SE_APLICA)|(N.*O INFORMADO))($|\\,| )",
                                                 categoria,
                                                 ignore.case = T)]

  }
  return(dt_ag)
}


# ==============================================================================.
# D. Representatividade no LideraGov ----
# ==============================================================================.



## função chi-quadrado para aderencia
calcula_chisq_aderencia <- function(p.v,pi.v){
  # stopifnot(sum(p.v) %in% c(1,100) & sum(pi.v)  %in% c(1,100))

  #retirando vazios e zeros
  p_vazios_n0  <- is.finite(p.v)
  pi_vazios_n0 <- is.finite(pi.v) & pi.v > 0

  p.v_n <- p.v[p_vazios_n0 & pi_vazios_n0]
  pi.v_n <- pi.v[p_vazios_n0 & pi_vazios_n0]

  if(length(p.v_n) >= 2 & length(pi.v_n) >= 2){
    if(sum(p.v_n) > 1) p.v_n <- p.v_n/100
    if(sum(pi.v_n) > 1) pi.v_n <- pi.v_n/100
    chisq.n <- sum(((p.v_n - pi.v_n)^2)/pi.v_n)
    return(chisq.n)
  }else{
    return(numeric(0))
  }
}

## totais apenas do lidera

#### >  equidades, proporções e chi-quadrados marginais -----

## percentuais marginais nas variáveis de interesse e outras
ativos_equidade_marginais <- agrega_junta_lidera(lidera_equidade_tab,
                                                 so_lidera_equidade_tab,
                                                 vars.v = c("no_cor_origem_etnica_ag",
                                                            "sexo",
                                                            "pcd"),
                                                 cruzados = F)

## se não é vazio e é NA em n_lidera, revisar
ativos_equidade_marginais[!(any_vazio),
                          `:=`(n_lidera = ifelse(is.na(n_lidera),0,n_lidera),
                               p_lidera = ifelse(is.na(p_lidera),0,p_lidera)
                          )]

## razões de equidade cruzadas
ativos_equidade_marginais[,`:=`(equidade_marginais = p_lidera/p_siape)]

## total observado no SIAPE no mês
ativos_equidade_marginais[,`:=`(geral_lidera = sum(n_lidera,na.rm = T)),
                          .(compet,variavel)]

## maior razão de probabilidade possível
ativos_equidade_marginais[,`:=`(razao_prop     = ifelse(n_siape > geral_lidera,
                                                        (1-p_siape)/p_siape,
                                                        NA)
)]



## medidas qui-quadrado cruzadas, mês a mês
ativos_equidade_marginais[!(any_vazio),# & compet > 201912,
                          .(n_categ = .N,
                            qui_quadrado = calcula_chisq_aderencia(p_lidera,p_siape)
                          ),
                          .(variavel,compet)] -> equidade_chisq_marginais


## contingência
equidade_chisq_marginais[,`:=`(coef_contin = sqrt(qui_quadrado/n_categ))]


# > SALVANDO ----


save(ativos_equidade_marginais,
     equidade_chisq_marginais,
     file = 'data-raw/data_pfgp/lidera_equidade_marginais.rda')




# ==============================================================================.
# E. Gratificações ----
# ==============================================================================.


### > Percentuais com gratificação ---
variaveis_interesse <- c("no_cor_origem_etnica_ag","sexo","pcd")
sapply(variaveis_interesse,
       function(vr){
         por_cpf_gratifica[(ativo & compet >= mes_fim_lidera),
                           .(variavel = vr,
                             n = .N,
                             n_gratifica =  sum(gratificacao_dw,na.rm = T)),
                           by = c("compet",vr)] %>%
           setnames(vr,"categoria")
       },
       simplify = F) %>% rbindlist(fill = T) %>%
  list(
    por_cpf_gratifica[(ativo & compet >= mes_fim_lidera),
            .(variavel = "geral",
              categoria = "geral",
              n = .N,
              n_gratifica = sum(gratificacao_dw,na.rm = T)),
            by = c("compet")],
    .)%>% rbindlist(fill = T) %>%
  setorder(variavel,categoria,compet) %>%
  setDT( ) %>%
  .[,p_gratifica := round(100*n_gratifica/n,1)] -> tab_p_gratifica


## filtro apenas nas categorias de interesse
tab_p_filtro <- tab_p_gratifica[categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres"),] %>%
  .[,`:=`(ano_mes = paste0(compet,'01') %>% as.Date("%Y%m%d") ,
          categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title())]

## lista de competências
lista_compet <- tab_p_filtro[,.(max_mes = max(compet)),.(ano = substr(compet,1,4))]



### > Evoluções de gratificação (início x fim) -----
mes_atual <- max(por_cpf_gratifica$compet)
por_cpf_gratifica %>%
  copy() %>%
  filter(compet == mes_fim_lidera | compet == mes_atual ) %>%
  mutate(d_fim_compet =
           difftime(
             paste0(compet,'01') %>% as.Date("%Y%m%d"),
             paste0(mes_fim_lidera,'01') %>% as.Date("%Y%m%d"),
             units = 'days'
           ) %>% as.numeric(),
         condicao = ifelse(!ativo,
                           "Inativo",
                           ifelse(gratificacao_dw %in% 1,
                                  "Com gratificação",
                                  "Sem gratificação")
         )) %>%
  arrange(nu_cpf,compet) %>%
  group_by(nu_cpf) %>%
  mutate(d_fim_compet = max(d_fim_compet),
         ordem_mes = paste0("t",1:n())) %>%
  ungroup()  %>%
  setDT() %>%
  dcast(
    formula = c('nu_cpf','d_fim_compet',variaveis_interesse) %>%
      paste0(collapse = " + ") %>%
      paste0(" ~ ordem_mes") %>%
      as.formula(),
    value.var = "condicao"
    )-> evos_gratifica


# filtros nos grupos de intersse
evos_gratifica_filtro <- evos_gratifica %>%
  copy %>%
  mutate(geral = 'geral') %>%
  melt(id.vars = c('nu_cpf','t1','t2','d_fim_compet'),
       measure.vars = variaveis_interesse %>% append('geral'),
       variable.name = 'variavel',
       value.name = 'categoria') %>%
  filter(categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres")) %>%
  mutate(categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title())

### > Evoluções de gratificação (mês a mês) -----
por_cpf_gratifica %>%
  copy() %>%
  arrange(nu_cpf,compet) %>%
  filter(compet >= mes_fim_lidera,
         ativo) %>%
  group_by(nu_cpf) %>%
  mutate(situacao_antes = head(gratificacao_dw,1),
         melhoria = gratificacao_dw %in% 1 & situacao_antes %in% c(0,NA)) %>%
  ungroup()  %>%
  setDT()  -> evos_gratifica_mes


# filtros nos grupos de intersse
evos_gratifica_mes_filtro <- evos_gratifica_mes %>%
  copy %>%
  mutate(geral = 'geral') %>%
  melt(id.vars = c('nu_cpf','compet','melhoria'),
       measure.vars = c('no_cor_origem_etnica_ag','sexo','pcd') %>% append('geral'),
       variable.name = 'variavel',
       value.name = 'categoria') %>%
  filter(categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres")) %>%
  mutate(categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title()) %>%
  setDT() %>%
  .[,.(.N,n_melhoria = sum(melhoria),p_melhoria = round(100*mean(melhoria),1)),
    .(compet,categoria)]


# > SALVANDO ----


save(tab_p_gratifica,
     tab_p_filtro,
     evos_gratifica,
     evos_gratifica_filtro,
     evos_gratifica_mes,
     evos_gratifica_mes_filtro,
     lista_compet,
     file = 'data-raw/data_pfgp/lidera_gratificacoes.rda')




# ==============================================================================.
# F. Funções ----
# ==============================================================================.



### > Percentuais com gratificação ---
variaveis_interesse <- c("no_cor_origem_etnica_ag","sexo","pcd")
sapply(variaveis_interesse,
       function(vr){
         por_cpf_mes[(ativo & compet >= mes_fim_lidera),
                           .(variavel = vr,
                             n = .N),
                           by = c("compet","nivel_lideranca",vr)] %>%
           setnames(vr,"categoria")
       },
       simplify = F) %>% rbindlist(fill = T) %>%
  list(
    por_cpf_mes[(ativo & compet >= mes_fim_lidera),
                .(variavel = "geral",
                  categoria = "geral",
                  n = .N),
                by = c("compet","nivel_lideranca")],
    .)%>% rbindlist(fill = T) %>%
  setorder(variavel,categoria,compet,nivel_lideranca) %>%
  setDT( ) %>%
  .[,p_nivel := round(100*n/sum(n),2),
    .(variavel,categoria,compet)] -> tab_p_funcao


## filtro apenas nas categorias de interesse
tab_p_funcao_filtro <- tab_p_funcoes[categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres"),] %>%
  .[,`:=`(ano_mes = paste0(compet,'01') %>% as.Date("%Y%m%d") ,
          categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title())]

## lista de competências
lista_compet_funcoes <- tab_p_funcoes_filtro[,.(max_mes = max(compet)),.(ano = substr(compet,1,4))]



### > Evoluções de gratificação (início x fim) -----
mes_atual <- max(tab_p_funcoes$compet)
por_cpf_mes %>%
  copy() %>%
  filter(compet == mes_fim_lidera | compet == mes_atual ) %>%
  mutate(d_fim_compet =
           difftime(
             paste0(compet,'01') %>% as.Date("%Y%m%d"),
             paste0(mes_fim_lidera,'01') %>% as.Date("%Y%m%d"),
             units = 'days'
           ) %>% as.numeric(),
         condicao = ifelse(!ativo,
                           "Inativo",
                           as.character(nivel_lideranca)
                           )
         ) %>%
  arrange(nu_cpf,compet) %>%
  group_by(nu_cpf) %>%
  mutate(d_fim_compet = max(d_fim_compet),
         ordem_mes = paste0("t",1:n())) %>%
  ungroup()  %>%
  setDT() %>%
  dcast(
    formula = c('nu_cpf','d_fim_compet',variaveis_interesse) %>%
      paste0(collapse = " + ") %>%
      paste0(" ~ ordem_mes") %>%
      as.formula(),
    value.var = "condicao"
  ) %>%
  .[,`:=`(
    t1 = factor(t1,levels = c("Inativo",levels(tab_p_funcoes$nivel_lideranca)),ordered = T),
    t2 = factor(t2,levels = c("Inativo",levels(tab_p_funcoes$nivel_lideranca)),ordered = T)
  )]-> evos_funcao


# filtros nos grupos de intersse
evos_funcao_filtro <- evos_funcao %>%
  copy %>%
  mutate(geral = 'geral') %>%
  melt(id.vars = c('nu_cpf','t1','t2','d_fim_compet'),
       measure.vars = variaveis_interesse %>% append('geral'),
       variable.name = 'variavel',
       value.name = 'categoria') %>%
  filter(categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres")) %>%
  mutate(categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title())

### > Evoluções de função (mês a mês) -----
por_cpf_mes %>%
  copy() %>%
  arrange(nu_cpf,compet) %>%
  filter(compet >= mes_fim_lidera,
         ativo) %>%
  group_by(nu_cpf) %>%
  mutate(situacao_antes = head(nivel_cce_fce,1),
         melhoria = nivel_cce_fce > situacao_antes) %>%
  ungroup()  %>%
  setDT()  -> evos_funcao_mes


# filtros nos grupos de intersse
evos_funcao_mes_filtro <- evos_funcao_mes %>%
  copy %>%
  mutate(geral = 'geral') %>%
  melt(id.vars = c('nu_cpf','compet','melhoria'),
       measure.vars = c('no_cor_origem_etnica_ag','sexo','pcd') %>% append('geral'),
       variable.name = 'variavel',
       value.name = 'categoria') %>%
  filter(categoria %in% c('geral','NEGRA',"Pessoa COM deficiência","Mulheres")) %>%
  mutate(categoria = ifelse(categoria == "NEGRA","Negros",categoria) %>% str_to_title()) %>%
  setDT() %>%
  .[,.(.N,n_melhoria = sum(melhoria),p_melhoria = round(100*mean(melhoria),1)),
    .(compet,categoria)]


# > SALVANDO ----


save(tab_p_funcao,
     tab_p_funcao_filtro,
     evos_funcao,
     evos_funcao_filtro,
     evos_funcao_mes,
     evos_funcao_mes_filtro,
     lista_compet_funcoes,
     file = 'data-raw/data_pfgp/lidera_funcoes.rda')


