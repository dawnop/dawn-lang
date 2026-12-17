cuda_tile.module @m {
  entry @causal_softmax_bf16_large(%arg0: tile<ptr<bf16>>, %arg1: tile<i32>, %arg2: tile<ptr<bf16>>) {
    %0 = make_token : token
    %1 = constant <i32: 0> : tile<i32>
    %2 = constant <i32: 3> : tile<i32>
    %3 = constant <i32: 1> : tile<i32>
    %4 = constant <f32: -Infinity> : tile<f32>
    %5 = constant <f32: 0.0> : tile<f32>
    %6, %7 = for %8 in (%1 to %2, step %3) : tile<i32> iter_values(%9 = %4, %10 = %5) -> (tile<f32>, tile<f32>) {
      %11 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
      %12 = make_tensor_view %11, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
      %13 = make_partition_view %12 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
      %14, %15, %16 = get_tile_block_id : tile<i32>
      %17, %18 = load_view_tko weak %13[%14, %8] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
      %19 = ftof %17 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
      %20 = constant <i32: 1024> : tile<i32>
      %21 = muli %8, %20 : tile<i32>
      %22 = reshape %21 : tile<i32> -> tile<1x1xi32>
      %23 = broadcast %22 : tile<1x1xi32> -> tile<1x1024xi32>
      %24 = iota : tile<1xi32>
      %25 = reshape %24 : tile<1xi32> -> tile<1x1xi32>
      %26 = broadcast %25 : tile<1x1xi32> -> tile<1x1024xi32>
      %27 = constant <i32: 0> : tile<1x1024xi32>
      %28 = muli %26, %27 : tile<1x1024xi32>
      %29 = addi %23, %28 : tile<1x1024xi32>
      %30 = iota : tile<1024xi32>
      %31 = reshape %30 : tile<1024xi32> -> tile<1x1024xi32>
      %32 = addi %29, %31 : tile<1x1024xi32>
      %33, %34, %35 = get_tile_block_id : tile<i32>
      %36 = addi %33, %arg1 : tile<i32>
      %37 = reshape %36 : tile<i32> -> tile<1x1xi32>
      %38 = broadcast %37 : tile<1x1xi32> -> tile<1x1024xi32>
      %39 = cmpi less_than_or_equal %32, %38, signed : tile<1x1024xi32> -> tile<1x1024xi1>
      %40 = constant <f32: -Infinity> : tile<1x1024xf32>
      %41 = select %39, %19, %40 : tile<1x1024xi1>, tile<1x1024xf32>
      %42 = reshape %41 : tile<1x1024xf32> -> tile<1024xf32>
      %43 = reduce %42 dim=0 identities=[-Infinity : f32] : tile<1024xf32> -> tile<f32> (%44: tile<f32>, %45: tile<f32>) {
        %46 = maxf %44, %45 : tile<f32>
        yield %46 : tile<f32>
      }
      %47 = maxf %9, %43 : tile<f32>
      %48 = subf %9, %47 rounding<nearest_even> : tile<f32>
      %49 = exp %48 : tile<f32>
      %50 = reshape %47 : tile<f32> -> tile<1x1xf32>
      %51 = broadcast %50 : tile<1x1xf32> -> tile<1x1024xf32>
      %52 = subf %41, %51 rounding<nearest_even> : tile<1x1024xf32>
      %53 = exp %52 : tile<1x1024xf32>
      %54 = reshape %53 : tile<1x1024xf32> -> tile<1024xf32>
      %55 = reduce %54 dim=0 identities=[0.0 : f32] : tile<1024xf32> -> tile<f32> (%56: tile<f32>, %57: tile<f32>) {
        %58 = addf %56, %57 rounding<nearest_even> : tile<f32>
        yield %58 : tile<f32>
      }
      %59 = mulf %10, %49 rounding<nearest_even> : tile<f32>
      %60 = addf %59, %55 rounding<nearest_even> : tile<f32>
      continue %47, %60 : tile<f32>, tile<f32>
    }
    %61 = constant <i32: 0> : tile<i32>
    %62 = assume div_by<16>, %arg0 : tile<ptr<bf16>>
    %63 = make_tensor_view %62, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
    %64 = make_partition_view %63 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %65, %66, %67 = get_tile_block_id : tile<i32>
    %68, %69 = load_view_tko weak %64[%65, %61] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %70 = ftof %68 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %71 = constant <i32: 1024> : tile<i32>
    %72 = muli %61, %71 : tile<i32>
    %73 = reshape %72 : tile<i32> -> tile<1x1xi32>
    %74 = broadcast %73 : tile<1x1xi32> -> tile<1x1024xi32>
    %75 = iota : tile<1xi32>
    %76 = reshape %75 : tile<1xi32> -> tile<1x1xi32>
    %77 = broadcast %76 : tile<1x1xi32> -> tile<1x1024xi32>
    %78 = constant <i32: 0> : tile<1x1024xi32>
    %79 = muli %77, %78 : tile<1x1024xi32>
    %80 = addi %74, %79 : tile<1x1024xi32>
    %81 = iota : tile<1024xi32>
    %82 = reshape %81 : tile<1024xi32> -> tile<1x1024xi32>
    %83 = addi %80, %82 : tile<1x1024xi32>
    %84, %85, %86 = get_tile_block_id : tile<i32>
    %87 = addi %84, %arg1 : tile<i32>
    %88 = reshape %87 : tile<i32> -> tile<1x1xi32>
    %89 = broadcast %88 : tile<1x1xi32> -> tile<1x1024xi32>
    %90 = cmpi less_than_or_equal %83, %89, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %91 = constant <f32: -Infinity> : tile<1x1024xf32>
    %92 = select %90, %70, %91 : tile<1x1024xi1>, tile<1x1024xf32>
    %93 = reshape %6 : tile<f32> -> tile<1x1xf32>
    %94 = broadcast %93 : tile<1x1xf32> -> tile<1x1024xf32>
    %95 = subf %92, %94 rounding<nearest_even> : tile<1x1024xf32>
    %96 = exp %95 : tile<1x1024xf32>
    %97 = reshape %7 : tile<f32> -> tile<1x1xf32>
    %98 = broadcast %97 : tile<1x1xf32> -> tile<1x1024xf32>
    %99 = divf %96, %98 rounding<nearest_even> : tile<1x1024xf32>
    %100 = ftof %99 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %101 = assume div_by<16>, %arg2 : tile<ptr<bf16>>
    %102 = make_tensor_view %101, shape = [8, 3072], strides = [3072, 1] : tensor_view<8x3072xbf16, strides=[3072, 1]>
    %103 = make_partition_view %102 : partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>
    %104, %105, %106 = get_tile_block_id : tile<i32>
    %107 = constant <i32: 4> : tile<i32>
    %108 = muli %105, %107 : tile<i32>
    %109 = store_view_tko weak %100, %103[%65, %108] token=%0 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %110 = constant <i32: 1> : tile<i32>
    %111, %112 = load_view_tko weak %64[%65, %110] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %113 = ftof %111 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %114 = constant <i32: 1024> : tile<i32>
    %115 = muli %110, %114 : tile<i32>
    %116 = reshape %115 : tile<i32> -> tile<1x1xi32>
    %117 = broadcast %116 : tile<1x1xi32> -> tile<1x1024xi32>
    %118 = iota : tile<1xi32>
    %119 = reshape %118 : tile<1xi32> -> tile<1x1xi32>
    %120 = broadcast %119 : tile<1x1xi32> -> tile<1x1024xi32>
    %121 = constant <i32: 0> : tile<1x1024xi32>
    %122 = muli %120, %121 : tile<1x1024xi32>
    %123 = addi %117, %122 : tile<1x1024xi32>
    %124 = iota : tile<1024xi32>
    %125 = reshape %124 : tile<1024xi32> -> tile<1x1024xi32>
    %126 = addi %123, %125 : tile<1x1024xi32>
    %127, %128, %129 = get_tile_block_id : tile<i32>
    %130 = addi %127, %arg1 : tile<i32>
    %131 = reshape %130 : tile<i32> -> tile<1x1xi32>
    %132 = broadcast %131 : tile<1x1xi32> -> tile<1x1024xi32>
    %133 = cmpi less_than_or_equal %126, %132, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %134 = constant <f32: -Infinity> : tile<1x1024xf32>
    %135 = select %133, %113, %134 : tile<1x1024xi1>, tile<1x1024xf32>
    %136 = subf %135, %94 rounding<nearest_even> : tile<1x1024xf32>
    %137 = exp %136 : tile<1x1024xf32>
    %138 = divf %137, %98 rounding<nearest_even> : tile<1x1024xf32>
    %139 = ftof %138 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %140 = constant <i32: 4> : tile<i32>
    %141 = muli %105, %140 : tile<i32>
    %142 = constant <i32: 1> : tile<i32>
    %143 = addi %141, %142 : tile<i32>
    %144 = store_view_tko weak %139, %103[%65, %143] token=%109 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    %145 = constant <i32: 2> : tile<i32>
    %146, %147 = load_view_tko weak %64[%65, %145] token=%0 : partition_view<tile=(1x1024), padding_value = neg_inf, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> tile<1x1024xbf16>, token
    %148 = ftof %146 rounding<nearest_even> : tile<1x1024xbf16> -> tile<1x1024xf32>
    %149 = constant <i32: 1024> : tile<i32>
    %150 = muli %145, %149 : tile<i32>
    %151 = reshape %150 : tile<i32> -> tile<1x1xi32>
    %152 = broadcast %151 : tile<1x1xi32> -> tile<1x1024xi32>
    %153 = iota : tile<1xi32>
    %154 = reshape %153 : tile<1xi32> -> tile<1x1xi32>
    %155 = broadcast %154 : tile<1x1xi32> -> tile<1x1024xi32>
    %156 = constant <i32: 0> : tile<1x1024xi32>
    %157 = muli %155, %156 : tile<1x1024xi32>
    %158 = addi %152, %157 : tile<1x1024xi32>
    %159 = iota : tile<1024xi32>
    %160 = reshape %159 : tile<1024xi32> -> tile<1x1024xi32>
    %161 = addi %158, %160 : tile<1x1024xi32>
    %162, %163, %164 = get_tile_block_id : tile<i32>
    %165 = addi %162, %arg1 : tile<i32>
    %166 = reshape %165 : tile<i32> -> tile<1x1xi32>
    %167 = broadcast %166 : tile<1x1xi32> -> tile<1x1024xi32>
    %168 = cmpi less_than_or_equal %161, %167, signed : tile<1x1024xi32> -> tile<1x1024xi1>
    %169 = constant <f32: -Infinity> : tile<1x1024xf32>
    %170 = select %168, %148, %169 : tile<1x1024xi1>, tile<1x1024xf32>
    %171 = subf %170, %94 rounding<nearest_even> : tile<1x1024xf32>
    %172 = exp %171 : tile<1x1024xf32>
    %173 = divf %172, %98 rounding<nearest_even> : tile<1x1024xf32>
    %174 = ftof %173 rounding<nearest_even> : tile<1x1024xf32> -> tile<1x1024xbf16>
    %175 = constant <i32: 4> : tile<i32>
    %176 = muli %105, %175 : tile<i32>
    %177 = constant <i32: 2> : tile<i32>
    %178 = addi %176, %177 : tile<i32>
    %179 = store_view_tko weak %174, %103[%65, %178] token=%144 : tile<1x1024xbf16>, partition_view<tile=(1x1024), padding_value = zero, tensor_view<8x3072xbf16, strides=[3072, 1]>, dim_map=[0, 1]>, tile<i32> -> token
    return
  }
}
